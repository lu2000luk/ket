defmodule Ket.AI.Videos do
  @moduledoc """
  Video generation as async jobs (04 §24.4, #142). The proxy (`KetWeb.AI.Proxy`) submits `POST /ai/v1/videos` like
  any request (auth, routing, the alias mapping, the provider attempt) and hands the provider's acceptance to
  `accept/2`, which writes the `ai_jobs` row (`Ket.AI.Job`, id = the request's `air_` id) and enqueues the first
  poll. From then on the job lives at that provider (no cross-provider fallback).

    * **Poll.** `Ket.AI.Jobs.Video` (queue `ai_async`, unique per job id) calls `poll/1`: `GET <base>/videos/<id>`
      with the provider's key, backoff 2 s, 4 s, 8 s, 16 s then every 30 s, until a terminal status or `expires_at`
      (env setting `settings.ai.video_job_ttl_min`, default 120; past it the job is cancelled at the provider and
      `expired`). The state is in the row, so any node resumes a job; `Ket.AI.Jobs.VideoSweep` (every minute)
      re-enqueues open jobs whose next poll is more than a minute late (a crashed node, a lost Oban row).
    * **Terminal.** One conditional update (`status` still open) moves the job to its terminal status, so
      concurrent pollers settle it once. On `completed`: usage `video_seconds` as reported (`usage.video_seconds`,
      OpenAI's `seconds`), else the requested duration (`usage_estimated`); cost = an upstream-reported cost, else
      the catalog's `price_video_second` (or `unit_prices.video_second["<resolution>"]`). Other terminal statuses
      cost what the provider reported, else zero. With media storage on (`ai_store_media`) the outputs are copied
      to `Ket.Storage` first (streamed to a temp file, capped by `media_max_bytes`). Then: the reservation is
      released, the single request row is recorded (`Ket.AI.Internal.record/1`: `ai_requests`, spend, budget
      alerts, the `[:ket, :ai, :request]` event) (`ts` = submit, `latency_ms` = to the
      terminal state) and the `callback_url`, if any, gets its delivery job.
    * **Budget reservation.** The estimate (`duration × price_video_second[resolution]`) is the row's
      `est_cost_micros` while the job is open: `reserved/1` is what open video jobs hold in an environment, and
      `[:ket, :ai, :budget, :reserve | :release]` telemetry marks both ends. shortcut: budgets (#82) add
      `reserved/1` to the spent amount in their admission check when they merge.
    * **Callback.** `callback_url` (an `sk` key, or a `vk` key whose `callback_hosts` allow the host) is POSTed by
      `Ket.AI.Jobs.VideoCallback` through `Ket.Egress` (SSRF guard, no private networks) on every terminal status:
      `{type: "video.generation.<status>", created_at, data: {id, status, usage, error, outputs}}` with
      `ket-signature: t=<unix s>,v1=<hex HMAC-SHA256(secret, "<t>.<raw body>")>` and
      `ket-idempotency-key: <air_id>:<status>`, 5 retries (10 s, 1 min, 5 min, 30 min, 2 h). The secret is the
      project secret `ai_callback_secret` of the environment, created on first use (read it with `secrets.reveal`).
    * **Content.** `content/4` answers from the stored copy, else a provider request (the output's URL, or
      `<base>/videos/<id>/content?index=<i>`; the provider key is only sent to the base URL's own scheme, host and
      port, and a URL elsewhere may not reach private networks), so neither
      the key nor an expiring URL reaches the client. Nothing stored and no provider: `410 output_expired`.
  """
  import Ecto.Query

  alias Ket.AI.{Adapter, Catalog, Formats, Internal, Job, Media, Provider, Relay, Snapshot, Usage}
  alias Ket.AI.Jobs.{Video, VideoCallback}
  alias Ket.{Error, Repo, Secrets}

  @open Job.open()
  @terminal [:completed, :failed, :cancelled, :expired]
  @default_ttl_min 120
  @max_ttl_min 10_080
  @secret "ai_callback_secret"
  @body_max 1_048_576
  @stale_s 60
  @delays [2, 4, 8, 16]
  @max_delay 30

  @doc "The video job TTL in minutes of an environment's `settings` JSON (`ai.video_job_ttl_min`, default 120)."
  @spec ttl_min(map() | nil) :: pos_integer()
  def ttl_min(%{"ai" => %{"video_job_ttl_min" => n}}) when is_integer(n) and n in 1..@max_ttl_min,
    do: n

  def ttl_min(_), do: @default_ttl_min

  @doc "The name of the project secret that signs callbacks."
  def secret_name, do: @secret

  # --- submit -------------------------------------------------------------------------------------------------------

  @doc """
  Whether the key may name the body's `callback_url` (04 §24.4): any `sk` key; a `vk` key only for an `https` URL
  whose host its `callback_hosts` list (exact, or `*.example.com` for subdomains). shortcut: the list is the virtual
  key settings of #82 (`snap.limits.vks[key_id].callback_hosts`); until that merges a `vk` has none.
  """
  @spec callback_ok(map(), map(), map()) :: :ok | {:error, Error.t()}
  def callback_ok(%{"callback_url" => url}, %{kind: :vk, key_id: id}, snap) when is_binary(url) do
    hosts = get_in(snap, [:limits, :vks, id, :callback_hosts]) || []

    if host_allowed?(hosts, url),
      do: :ok,
      else:
        {:error,
         Error.new(
           :invalid_input,
           "a virtual key may only name an https callback_url on a host in its callback_hosts",
           %{reason: "callback_not_allowed"}
         )}
  end

  def callback_ok(_body, _auth, _snap), do: :ok

  @doc false
  def host_allowed?(hosts, url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} when is_binary(h) and h != "" ->
        h = String.downcase(h)

        Enum.any?(hosts, fn
          "*." <> base -> String.ends_with?(h, "." <> String.downcase(base))
          host when is_binary(host) -> String.downcase(host) == h
          _ -> false
        end)

      _ ->
        false
    end
  end

  @doc "The cost estimate of `secs` seconds of video at the prices of catalog `data`, in micro-USD (0 unpriced)."
  @spec estimate(map() | nil, map(), number(), atom() | String.t() | nil) :: non_neg_integer()
  def estimate(data, body, secs, api_type \\ nil) do
    {c, _missing} =
      Catalog.cost(
        data,
        %{Usage.normalize(:oa_video, %{}) | video_seconds: secs},
        variant(body, api_type)
      )

    c
  end

  # the price variant: on OpenAI the frame `size` sent upstream (what it renders), else `resolution`
  defp variant(%{"size" => s}, t) when t in [:openai, "openai"] and is_binary(s), do: s
  defp variant(%{"resolution" => r}, _t) when is_binary(r), do: r
  defp variant(_, _t), do: nil

  @doc """
  Records the provider's acceptance of a submitted job (`body`, its 2xx answer, which must carry the provider's job
  `id`) and enqueues the first poll. `i`: `rid`, `auth` (`kind`, `env_id`, `org_id`, `key_id`), `project_id`,
  `target` (resolved target), `model` (the client's name), `body` (the upstream request body), `callback_url`,
  `est_seconds`, `entry_data` (catalog row data or nil), `attempts`, `ttl_min`.
  """
  @spec accept(map(), binary()) :: {:ok, Job.t()} | {:error, Error.t()}
  def accept(i, body) do
    case Usage.decode(body) do
      %{"id" => uid} = doc when is_binary(uid) and uid != "" and byte_size(uid) <= 512 ->
        insert_job(i, doc, uid)

      _ ->
        {:error, Error.new(:upstream_error, "the provider accepted the video job without an id")}
    end
  end

  defp insert_job(i, doc, uid) do
    now = DateTime.utc_now()
    p = i.target.provider
    # OpenAI's fields as sent upstream, so the stored params price what the provider renders
    body =
      if p.api_type == :openai and is_map(i.body),
        do: Adapter.OpenAI.video_body(i.body),
        else: i.body

    est = estimate(i.entry_data, body, i.est_seconds, p.api_type)

    job = %Job{
      id: i.rid,
      org_id: i.auth.org_id,
      project_id: i.project_id,
      env_id: i.auth.env_id,
      key_id: i.auth.key_id,
      key_kind: i.auth.kind,
      provider_id: p.id,
      api_type: to_string(p.api_type),
      model: i.model,
      alias_id: i.target[:alias_id],
      upstream_model: i.target.upstream_model,
      upstream_job_id: uid,
      status: if(status(doc["status"]) == :in_progress, do: :in_progress, else: :queued),
      progress: int(doc["progress"]),
      params: params(body),
      callback_url: if(is_binary(i.callback_url), do: i.callback_url),
      est_cost_micros: est,
      outputs: [],
      attempts: i.attempts,
      polls: 0,
      next_poll_at: DateTime.add(now, hd(@delays), :second),
      expires_at: DateTime.add(now, i.ttl_min * 60, :second)
    }

    case Repo.insert(job) do
      {:ok, job} ->
        enqueue(job.id, hd(@delays))

        :telemetry.execute(
          [:ket, :ai, :budget, :reserve],
          %{micros: est},
          telemetry_meta(job)
        )

        {:ok, job}

      {:error, cs} ->
        {:error, Error.from_changeset(cs)}
    end
  end

  # the fields cost and usage read back from the stored params; always kept
  @priced ~w(duration resolution size seconds)
  @str_max 2000
  @params_max 16_384

  @doc false
  # the stored request params (04 §17.1, no media): no model or callback, the reference image and any data URL a
  # placeholder, strings cut to 2000 bytes; over 16 KiB in all only the priced fields stay
  def params(body) when is_map(body) do
    p =
      body
      |> Map.drop(["model", "callback_url"])
      |> Map.new(fn
        {"image", %{} = m} ->
          {"image", %{"$media" => %{"bytes" => byte_size(Jason.encode!(clean(m)))}}}

        {k, v} ->
          {k, redact(v)}
      end)

    if byte_size(Jason.encode!(p)) > @params_max,
      do: p |> Map.take(@priced) |> Map.put("$truncated", true),
      else: p
  end

  def params(_), do: %{}

  defp redact("data:" <> _ = d), do: %{"$media" => %{"bytes" => byte_size(d)}}

  # cut on a byte boundary, then drop a split UTF-8 tail
  defp redact(s) when is_binary(s) and byte_size(s) > @str_max,
    do: s |> binary_part(0, @str_max) |> String.chunk(:valid) |> hd()

  defp redact(%{} = m), do: Map.new(m, fn {k, v} -> {k, redact(v)} end)
  defp redact(l) when is_list(l), do: Enum.map(l, &redact/1)
  defp redact(v), do: clean(v)

  # :json-decoded values (null is :null) to Jason-encodable ones
  defp clean(:null), do: nil
  defp clean(%{} = m), do: Map.new(m, fn {k, v} -> {k, clean(v)} end)
  defp clean(l) when is_list(l), do: Enum.map(l, &clean/1)
  defp clean(v), do: v

  @doc "The `202` answer of a submitted job."
  @spec submitted(Job.t()) :: map()
  def submitted(j),
    do: %{
      "id" => j.id,
      "object" => "video.job",
      "status" => to_string(j.status),
      "model" => j.model,
      "polling_url" => "/ai/v1/videos/#{j.id}",
      "created_at" => iso(j.inserted_at),
      "expires_at" => iso(j.expires_at)
    }

  defp enqueue(id, delay) do
    Oban.insert(Video.new(%{"id" => id}, schedule_in: delay))
  rescue
    # no Oban instance on this node (a test without one): the sweep re-enqueues the job
    e in [RuntimeError, ArgumentError] -> {:error, e}
  end

  @doc "The micro-USD that open video jobs of `env_id` hold against its budgets (04 §24.4)."
  @spec reserved(String.t()) :: non_neg_integer()
  def reserved(env_id) do
    from(j in Job,
      where: j.env_id == ^env_id and j.status in ^@open,
      select: sum(j.est_cost_micros)
    )
    |> Repo.one()
    |> case do
      nil -> 0
      %Decimal{} = d -> Decimal.to_integer(d)
      n -> n
    end
  end

  # --- poll ---------------------------------------------------------------------------------------------------------

  @doc """
  One poll of job `id` (the work of `Ket.AI.Jobs.Video`): `{:snooze, seconds}` while it is open, `:ok` once it is
  terminal (or unknown).
  """
  @spec poll(String.t()) :: :ok | {:snooze, pos_integer()}
  def poll(id) do
    case Repo.get(Job, id) do
      %Job{status: s} = j when s in @open -> poll_open(j, DateTime.utc_now())
      _ -> :ok
    end
  end

  defp poll_open(j, now) do
    p = provider(j)

    cond do
      DateTime.compare(now, j.expires_at) != :lt ->
        if p, do: cancel_upstream(p, j)

        finish(j, :expired, %{
          error: %{"code" => "expired", "message" => "the job did not finish within its TTL"}
        })

        :ok

      p == nil ->
        finish(j, :failed, %{
          error: %{
            "code" => "provider_unavailable",
            "message" => "the job's provider is no longer available in this environment"
          }
        })

        :ok

      true ->
        poll_upstream(j, p, now)
    end
  end

  defp poll_upstream(j, p, now) do
    case get_json(p, job_url(p, j)) do
      {:ok, doc} ->
        f = parse(doc)

        if f.status in @terminal do
          finish(j, f.status, f, p)
          :ok
        else
          wait(j, f.status || j.status, f.progress || j.progress, now)
        end

      {:error, :not_found} ->
        finish(j, :failed, %{
          error: %{"code" => "not_found", "message" => "the provider no longer knows the job"}
        })

        :ok

      {:error, _transient} ->
        wait(j, j.status, j.progress, now)
    end
  end

  defp wait(j, status, progress, now) do
    left = max(DateTime.diff(j.expires_at, now, :second), 1)
    delay = j.polls |> then(&Enum.at(@delays, &1, @max_delay)) |> min(left)

    Repo.update_all(from(x in Job, where: x.id == ^j.id and x.status in ^@open),
      set: [
        status: status,
        progress: progress,
        polls: j.polls + 1,
        next_poll_at: DateTime.add(now, delay, :second),
        updated_at: now
      ]
    )

    {:snooze, delay}
  end

  @doc """
  A provider's job answer (OpenRouter, OpenAI Videos or an OpenAI-compatible server) as `status` (nil when
  unknown), `progress`, `outputs` (`outputs[]` or OpenRouter's `unsigned_urls`), `usage` (`Ket.AI.Usage`) and
  `error`.
  """
  @spec parse(map()) :: map()
  def parse(doc) do
    u = if is_map(doc["usage"]), do: doc["usage"], else: %{}
    u = Map.put_new(u, "seconds", doc["seconds"] || doc["duration"])

    %{
      status: status(doc["status"]),
      progress: int(doc["progress"]),
      outputs: outputs(doc),
      usage: Usage.normalize(:oa_video, u),
      error: error(doc["error"])
    }
  end

  @doc false
  def status(s) when s in ["queued", "pending", "submitted", "created"], do: :queued

  def status(s) when s in ["in_progress", "processing", "running", "generating", "started"],
    do: :in_progress

  def status(s) when s in ["completed", "succeeded", "success", "done"], do: :completed
  def status(s) when s in ["failed", "error", "errored"], do: :failed
  def status(s) when s in ["cancelled", "canceled"], do: :cancelled
  def status("expired"), do: :expired
  def status(_), do: nil

  # a job yields a few videos: more is a broken or hostile provider, and each one is a download
  @max_outputs 10

  defp outputs(%{"outputs" => [_ | _] = outs}) do
    for {o, i} <- outs |> Enum.take(@max_outputs) |> Enum.with_index(), is_map(o) do
      %{
        "index" => int(o["index"]) || i,
        "mime" => str(o["mime"]) || str(o["content_type"]),
        "bytes" => int(o["bytes"]),
        "url" => str(o["url"])
      }
    end
  end

  defp outputs(%{"unsigned_urls" => [_ | _] = urls}) do
    for {u, i} <- urls |> Enum.take(@max_outputs) |> Enum.with_index(),
        is_binary(u),
        do: %{"index" => i, "mime" => nil, "bytes" => nil, "url" => u}
  end

  defp outputs(_), do: []

  defp error(%{} = e),
    do: %{
      "code" => str(e["code"]) || str(e["type"]) || "upstream_error",
      "message" => String.slice(str(e["message"]) || "the provider reported a failure", 0, 2000)
    }

  defp error(e) when is_binary(e),
    do: %{"code" => "upstream_error", "message" => String.slice(e, 0, 2000)}

  defp error(_), do: nil

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(n) when is_float(n) and n >= 0, do: trunc(n)
  defp int(_), do: nil

  defp str(s) when is_binary(s) and s != "", do: s
  defp str(_), do: nil

  # --- terminal -----------------------------------------------------------------------------------------------------

  @doc false
  # moves an open job to `status` once (a concurrent poller's update finds it terminal and changes nothing)
  def finish(j, status, f, p \\ nil) do
    now = DateTime.utc_now()
    snap = Snapshot.get(j.env_id)

    outputs =
      if status == :completed,
        do: completed_outputs(j, f[:outputs] || [], p, snap),
        else: j.outputs

    {usage, estimated} = final_usage(j, status, f[:usage])
    {cost, missing} = final_cost(j, status, usage, p, snap)

    set = [
      status: status,
      progress: if(status == :completed, do: 100, else: j.progress),
      outputs: outputs,
      usage: Map.new(usage, fn {k, v} -> {Atom.to_string(k), v} end),
      cost_micros: cost,
      error: if(status != :completed, do: f[:error]),
      completed_at: now,
      next_poll_at: nil,
      updated_at: now
    ]

    case Repo.update_all(from(x in Job, where: x.id == ^j.id and x.status in ^@open), set: set) do
      {1, _} ->
        j = struct(j, set)
        terminal(j, usage, estimated, missing)
        {:ok, j}

      _ ->
        current = Repo.get(Job, j.id)
        if current, do: drop_orphans(j, outputs, current)
        {:ok, current}
    end
  end

  # lost the race (a cancel or DELETE settled the job first): what this call stored is referenced by nothing, so it
  # goes; a concurrent poller that completed it wrote the same keys and its row references them, so they stay
  defp drop_orphans(j, outputs, current) do
    if Enum.any?(outputs, &is_binary(&1["ref"])) and
         not Enum.any?(current.outputs, &is_binary(&1["ref"])),
       do: Media.delete_outputs(scope(j), j.id)
  end

  defp completed_outputs(j, outs, p, snap) do
    outs =
      if outs == [],
        do: [%{"index" => 0, "mime" => nil, "bytes" => nil, "url" => nil}],
        else: outs

    media = Map.get(snap, :media, Media.defaults())
    if media.store and p != nil, do: store_outputs(j, outs, p, media), else: outs
  end

  # the downloads may outlast the sweep's staleness: push the next poll past the poll job's 15 min timeout first
  defp store_outputs(j, outs, p, media) do
    scope = scope(j)

    Repo.update_all(from(x in Job, where: x.id == ^j.id and x.status in ^@open),
      set: [next_poll_at: DateTime.add(DateTime.utc_now(), 900, :second)]
    )

    outs = Enum.map(outs, &store_output(&1, j, p, scope, media.max_bytes))
    stored = Enum.filter(outs, &is_binary(&1["ref"]))
    if stored != [], do: Media.put_manifest(scope, j.id, j.key_id, j.key_kind, stored)
    outs
  end

  defp store_output(o, j, p, scope, max) do
    case download(p, j, o, max) do
      {:ok, path, mime} -> store_download(o, j, scope, path, mime)
      {:error, :too_large} -> Map.put(o, "not_stored", "too_large")
      {:error, _} -> Map.put(o, "not_stored", "error")
    end
  end

  # `path` is the temp file download/4 built from the job id, never from input
  # sobelow_skip ["Traversal.FileModule"]
  defp store_download(o, j, scope, path, mime) do
    case Media.store_file(scope, j.id, o["index"], path, mime || o["mime"]) do
      {:ok, m} -> Map.merge(o, %{"mime" => m.mime, "bytes" => m.bytes, "ref" => m.ref})
      {:error, _} -> Map.put(o, "not_stored", "error")
    end
  after
    File.rm(path)
  end

  # the provider's output streamed to a temp file, at most `max` bytes
  # the path is built from the job id and a unique integer under the system temp dir, never from input
  # sobelow_skip ["Traversal.FileModule"]
  defp download(p, j, o, max) do
    path =
      Path.join(
        System.tmp_dir!(),
        "ket-video-#{j.id}-#{o["index"]}-#{System.unique_integer([:positive])}"
      )

    case Relay.open(content_request(p, j, o), ttfb_ms: 60_000) do
      {:ok, %{status: s} = r} when s in 200..299 ->
        {:ok, fd} = File.open(path, [:write, :binary])

        result =
          Relay.stream(
            r,
            0,
            fn
              {:data, bin}, n when n + byte_size(bin) > max ->
                {:halt, :too_large}

              {:data, bin}, n ->
                :ok = IO.binwrite(fd, bin)
                {:cont, n + byte_size(bin)}

              :ping, n ->
                {:cont, n}
            end,
            idle_ms: 60_000
          )

        File.close(fd)

        case result do
          {:ok, _} ->
            {:ok, path, content_type(r.headers)}

          {:halted, :too_large} ->
            File.rm(path)
            {:error, :too_large}

          _ ->
            File.rm(path)
            {:error, :failed}
        end

      {:ok, r} ->
        Relay.close(r)
        {:error, :failed}

      {:error, _} = e ->
        e
    end
  end

  defp content_type(headers) do
    case List.keyfind(headers, "content-type", 0) do
      {_, v} -> v |> String.split(";") |> hd() |> String.trim()
      nil -> nil
    end
  end

  defp final_usage(j, :completed, u) do
    u = u || Usage.normalize(:oa_video, %{})

    if u.video_seconds > 0,
      do: {u, false},
      else: {%{u | video_seconds: requested(j)}, true}
  end

  defp final_usage(_j, _status, u),
    do:
      {%{Usage.normalize(:oa_video, %{}) | upstream_cost_micros: u && u.upstream_cost_micros},
       false}

  defp requested(j) do
    case j.params["duration"] do
      n when is_number(n) and n > 0 -> n
      _ -> Formats.default_video_seconds()
    end
  end

  defp final_cost(_j, _status, %{upstream_cost_micros: c}, _p, _snap) when is_integer(c),
    do: {c, false}

  defp final_cost(j, :completed, u, p, snap) do
    entry = p && Catalog.entry(p, j.upstream_model, Map.get(snap, :overrides, %{}))
    Catalog.cost(entry && entry.data, u, variant(j.params, j.api_type))
  end

  defp final_cost(_j, _status, _u, _p, _snap), do: {0, false}

  defp terminal(j, usage, estimated, missing) do
    meta = telemetry_meta(j)
    :telemetry.execute([:ket, :ai, :budget, :release], %{micros: j.est_cost_micros}, meta)
    emit(j, usage, estimated, missing)
    if is_binary(j.callback_url), do: callback(j)
    :ok
  end

  defp telemetry_meta(j),
    do: %{request_id: j.id, env_id: j.env_id, key_id: j.key_id, status: j.status}

  # the single request row of the job (04 §24.4, `Ket.AI.Internal.record/1`, origin `app`): ts = submit, latency to
  # the terminal state, the job's final cost
  defp emit(j, usage, estimated, missing) do
    us = DateTime.diff(j.completed_at, j.inserted_at, :microsecond)

    Internal.record(%{
      duration_us: us,
      ts_ms: DateTime.to_unix(j.inserted_at, :millisecond),
      origin: :app,
      purpose: nil,
      charge: %{provider: j.cost_micros || 0, cost: j.cost_micros || 0, insured: false},
      request_id: j.id,
      org_id: j.org_id,
      env_id: j.env_id,
      key_id: j.key_id,
      key_kind: j.key_kind,
      model: j.model,
      alias_id: j.alias_id,
      provider_id: j.provider_id,
      api_type: String.to_existing_atom(j.api_type),
      upstream_model: j.upstream_model,
      model_kind: :video,
      ingress_format: :oa_video,
      egress_format: :oa_video,
      translated: false,
      stream: false,
      attempts: j.attempts,
      abort_action: nil,
      status: row_status(j.status),
      job_status: j.status,
      http_status: 202,
      error: j.error && j.error["code"],
      usage: usage,
      usage_estimated: estimated,
      finish_reason: nil,
      ts: j.inserted_at,
      latency_ms: div(us, 1000),
      cost_micros: j.cost_micros,
      missing_price: missing,
      cost_variant: variant(j.params, j.api_type),
      outputs:
        for(
          o <- j.outputs,
          do:
            %{index: o["index"], mime: o["mime"], bytes: o["bytes"] || 0}
            |> then(&if(o["ref"], do: Map.put(&1, :ref, o["ref"]), else: &1))
            |> then(&if(o["not_stored"], do: Map.put(&1, :not_stored, o["not_stored"]), else: &1))
        ),
      media_bytes_out: j.outputs |> Enum.map(&(&1["bytes"] || 0)) |> Enum.sum(),
      # the stored submit params (media already placeholders) and the job's final poll view
      request_body: Jason.encode!(Map.put(j.params, "model", j.model)),
      response: Jason.encode!(view(j))
    })
  end

  defp row_status(:completed), do: :ok
  defp row_status(:failed), do: :upstream_error
  defp row_status(s), do: s

  # --- views, reads, cancel -----------------------------------------------------------------------------------------

  @doc """
  The client view of a job (`GET /ai/v1/videos/{id}`): `id`, `object`, `status`, `model`, `progress`, `outputs`
  (`index`, `mime`, `bytes`, `url` = the Ket content route, `stored`), `usage` (`video_seconds`, `cost` in USD,
  `cost_micros`), `error`, `created_at`, `completed_at`, `expires_at`; nil fields left out.
  """
  @spec view(Job.t()) :: map()
  def view(j) do
    %{
      "id" => j.id,
      "object" => "video.job",
      "status" => to_string(j.status),
      "model" => j.model,
      "progress" => j.progress,
      "outputs" => Enum.map(j.outputs, &output_view(j, &1)),
      "usage" => usage_view(j),
      "error" => j.error,
      "polling_url" => "/ai/v1/videos/#{j.id}",
      "created_at" => iso(j.inserted_at),
      "completed_at" => iso(j.completed_at),
      "expires_at" => iso(j.expires_at)
    }
    |> Map.reject(fn {_k, v} -> v == nil end)
  end

  defp output_view(j, o),
    do: %{
      "index" => o["index"],
      "mime" => o["mime"],
      "bytes" => o["bytes"],
      "url" => "/ai/v1/videos/#{j.id}/content?index=#{o["index"]}",
      "stored" => is_binary(o["ref"])
    }

  @doc false
  def usage_view(%Job{usage: %{} = u, cost_micros: c}),
    do: %{
      "video_seconds" => u["video_seconds"] || 0,
      "cost" => (c || 0) / 1_000_000,
      "cost_micros" => c || 0
    }

  def usage_view(_), do: nil

  defp iso(nil), do: nil
  defp iso(%DateTime{} = t), do: DateTime.to_iso8601(t)

  @doc """
  Job `id` of `env_id`. With `auth` (`kind`, `key_id`), a `vk` key sees only the jobs it created; anything else is
  `not_found`.
  """
  @spec get(String.t(), String.t(), map() | nil) :: {:ok, Job.t()} | {:error, Error.t()}
  def get(env_id, id, auth \\ nil) do
    with {:ok, _} <- Ket.ID.decode(id, "air"),
         %Job{} = j <- Repo.one(from(j in Job, where: j.id == ^id and j.env_id == ^env_id)),
         true <- auth == nil or auth.kind == :sk or j.key_id == auth.key_id do
      {:ok, j}
    else
      _ -> {:error, Error.new(:not_found, "no such video job")}
    end
  end

  @doc """
  A page of `env_id`'s jobs, newest first. Opts: `status` (a status string), `key_id`, `limit`, `after`.
  """
  @spec list(String.t(), keyword()) :: {:ok, {[Job.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts) do
    q = from(j in Job, where: j.env_id == ^env_id)

    q =
      case Enum.find(Job.statuses(), &(to_string(&1) == opts[:status])) do
        nil -> q
        s -> where(q, [j], j.status == ^s)
      end

    q = if is_binary(opts[:key_id]), do: where(q, [j], j.key_id == ^opts[:key_id]), else: q
    Repo.Page.query(q, [desc: :id], opts[:limit], opts[:after])
  end

  @doc """
  Cancels job `id` of `env_id` if it is still open (the provider is asked to cancel it; the job ends `cancelled`).
  Opts: `auth` (as `get/3`), `delete_outputs` (also delete its stored outputs, as `DELETE /ai/v1/videos/{id}`).
  """
  @spec cancel(String.t(), String.t(), keyword()) :: {:ok, Job.t()} | {:error, Error.t()}
  def cancel(env_id, id, opts \\ []) do
    with {:ok, j} <- get(env_id, id, opts[:auth]) do
      {:ok, j} = cancel_open(j)
      {:ok, if(opts[:delete_outputs], do: delete_outputs(j), else: j)}
    end
  end

  defp cancel_open(%{status: s} = j) when s in @open do
    p = provider(j)
    if p, do: cancel_upstream(p, j)
    finish(j, :cancelled, %{})
  end

  defp cancel_open(j), do: {:ok, j}

  defp delete_outputs(j) do
    if Enum.any?(j.outputs, &is_binary(&1["ref"])) do
      _ = Media.delete_outputs(scope(j), j.id)
      outs = Enum.map(j.outputs, &(&1 |> Map.delete("ref") |> Map.put("not_stored", "deleted")))

      Repo.update_all(from(x in Job, where: x.id == ^j.id),
        set: [outputs: outs, updated_at: DateTime.utc_now()]
      )

      %{j | outputs: outs}
    else
      j
    end
  end

  @doc """
  Where output `index` (a query string value, default 0) of a completed job is read from: `{:stored, mime, ref}`
  (a `Ket.Storage` key) or `{:upstream, request}` (a `Ket.AI.Relay` request to the provider). `conflict` while the
  job is not completed, `output_expired` (410) when there is no stored copy and no provider.
  """
  @spec content(String.t(), String.t(), String.t() | nil, map()) ::
          {:stored, String.t(), String.t()} | {:upstream, map()} | {:error, Error.t()}
  def content(env_id, id, index, auth) do
    with {:ok, j} <- get(env_id, id, auth),
         :ok <- completed(j),
         {:ok, i} <- index(index),
         {:ok, o} <- output(j, i) do
      cond do
        is_binary(o["ref"]) -> {:stored, o["mime"] || "video/mp4", o["ref"]}
        p = provider(j) -> {:upstream, content_request(p, j, o)}
        true -> {:error, expired()}
      end
    end
  end

  defp completed(%Job{status: :completed}), do: :ok

  defp completed(j),
    do: {:error, Error.new(:conflict, "the video job is #{j.status}; content needs completed")}

  defp index(nil), do: {:ok, 0}

  defp index(s) do
    case Integer.parse(s) do
      {i, ""} when i >= 0 -> {:ok, i}
      _ -> {:error, Error.new(:invalid_input, "index is a non-negative integer")}
    end
  end

  defp output(j, i) do
    case Enum.find(j.outputs, &(&1["index"] == i)) do
      nil -> {:error, Error.new(:not_found, "the job has no output #{i}")}
      o -> {:ok, o}
    end
  end

  @doc "The `410 output_expired` error."
  def expired,
    do:
      Error.new(
        :output_expired,
        "the video is no longer available: not stored and the provider's copy expired"
      )

  @doc "A stored object: `{:file, path, size}` on local storage, else `{:data, binary}`."
  @spec source(String.t()) :: {:file, String.t(), non_neg_integer()} | {:data, binary()} | :error
  # the path is Ket.Storage's own for a key Ket stored
  # sobelow_skip ["Traversal.FileModule"]
  def source(ref) do
    with {:ok, path} <- Ket.Storage.local_path(ref),
         {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path) do
      {:file, path, size}
    else
      _ ->
        case Ket.Storage.get(ref) do
          {:ok, bin} -> {:data, bin}
          _ -> :error
        end
    end
  end

  # --- provider requests --------------------------------------------------------------------------------------------

  defp provider(j) do
    j.env_id
    |> Snapshot.get()
    |> Map.get(:providers, %{})
    |> Map.values()
    |> Enum.find(&(&1.id == j.provider_id))
  end

  defp job_url(p, j),
    do:
      Adapter.join(
        p.base_url,
        "/videos/" <> URI.encode(j.upstream_job_id, &URI.char_unreserved?/1)
      )

  @doc false
  # an output's URL (relative ones against the base URL), else `<base>/videos/<id>/content?index=<i>`; the provider's
  # auth headers go only to the provider's own host (a signed URL elsewhere needs none)
  def content_request(p, j, o) do
    url =
      case o["url"] do
        u when is_binary(u) and u != "" -> p.base_url |> URI.merge(u) |> URI.to_string()
        _ -> job_url(p, j) <> "/content?index=#{o["index"]}"
      end

    own = same_origin?(url, p.base_url)
    auth = if own, do: Provider.headers(p), else: []

    # the base URL is the admin's choice (private networks allowed); a provider-supplied URL elsewhere is not
    %{method: "GET", url: url, headers: auth, body: nil, allow_private: own}
  end

  defp same_origin?(a, b) do
    {a, b} = {URI.parse(a), URI.parse(b)}

    a.scheme == b.scheme and is_binary(a.host) and is_binary(b.host) and
      String.downcase(a.host) == String.downcase(b.host) and a.port == b.port
  end

  defp get_json(p, url) do
    req = %{
      method: "GET",
      url: url,
      headers: [{"accept", "application/json"} | Provider.headers(p)],
      body: nil
    }

    case Relay.open(req, ttfb_ms: 30_000) do
      {:ok, %{status: s} = r} when s in 200..299 ->
        json_body(r)

      {:ok, %{status: s} = r} when s in [404, 410] ->
        Relay.close(r)
        {:error, :not_found}

      {:ok, r} ->
        Relay.close(r)
        {:error, {:status, r.status}}

      {:error, _} = e ->
        e
    end
  end

  defp json_body(r) do
    with {:ok, b} <- Relay.read_body(r, @body_max, 30_000) do
      case Usage.decode(b) do
        %{} = d -> {:ok, d}
        _ -> {:error, :bad_body}
      end
    end
  end

  # best effort: the job ends cancelled or expired here whatever the provider answers
  defp cancel_upstream(p, j) do
    req = %{
      method: "DELETE",
      url: job_url(p, j),
      headers: [{"accept", "application/json"} | Provider.headers(p)],
      body: nil
    }

    case Relay.open(req, ttfb_ms: 10_000) do
      {:ok, r} -> Relay.read_body(r, @body_max, 10_000)
      e -> e
    end
  end

  defp scope(j), do: %{org_id: j.org_id, project_id: j.project_id, env_id: j.env_id}

  # --- resume -------------------------------------------------------------------------------------------------------

  @doc """
  Re-enqueues the poll of every open job whose next poll is over a minute late (its node crashed, or its Oban row
  was lost): any node resumes a job from its row (04 §24.4). Opts: `now`. Returns how many it enqueued.
  """
  @spec sweep(keyword()) :: {:ok, non_neg_integer()}
  def sweep(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    stale = DateTime.add(now, -@stale_s, :second)

    ids =
      Repo.all(
        from(j in Job,
          where: j.status in ^@open and (is_nil(j.next_poll_at) or j.next_poll_at < ^stale),
          select: j.id,
          limit: 1000
        )
      )

    Enum.each(ids, &enqueue(&1, 0))
    {:ok, length(ids)}
  end

  # --- callbacks ----------------------------------------------------------------------------------------------------

  defp callback(j) do
    body =
      Jason.encode!(%{
        "type" => "video.generation.#{j.status}",
        "created_at" => iso(j.completed_at),
        "data" => %{
          "id" => j.id,
          "status" => to_string(j.status),
          "usage" => usage_view(j),
          "error" => j.error,
          "outputs" => Enum.map(j.outputs, &output_view(j, &1))
        }
      })

    args = %{
      "job_id" => j.id,
      "status" => to_string(j.status),
      "url" => j.callback_url,
      "body" => body,
      "org_id" => j.org_id,
      "project_id" => j.project_id,
      "env_id" => j.env_id
    }

    Oban.insert(VideoCallback.new(args))
  rescue
    e in [RuntimeError, ArgumentError] -> {:error, e}
  end

  @doc """
  Sends one callback delivery (the work of `Ket.AI.Jobs.VideoCallback`): `:ok` on a 2xx, `{:error, reason}` to
  retry, `{:cancel, reason}` when the URL is refused by the egress guard.
  """
  @spec deliver(map()) :: :ok | {:error, String.t()} | {:cancel, String.t()}
  def deliver(%{"url" => url, "body" => body, "job_id" => id, "status" => st} = a) do
    case callback_secret(a["org_id"], a["project_id"], a["env_id"]) do
      {:ok, secret} ->
        ts = System.os_time(:second)

        headers = [
          {"content-type", "application/json"},
          {"user-agent", "Ket-AI/1"},
          {"ket-signature", sign(secret, ts, body)},
          {"ket-idempotency-key", "#{id}:#{st}"}
        ]

        allow = Keyword.get(Application.get_env(:ket, Ket.AI, []), :callback_allow_hosts, [])

        case Ket.Egress.request("POST", url, headers, body, timeout: 10_000, allow_hosts: allow) do
          {:ok, %{status: s}} when s in 200..299 -> :ok
          {:ok, %{status: s}} -> {:error, "callback answered #{s}"}
          {:error, {:blocked, why}} -> {:cancel, "callback_url blocked (#{why} address)"}
          {:error, :invalid_url} -> {:cancel, "callback_url is not a valid URL"}
          {:error, why} -> {:error, "callback failed: #{inspect(why)}"}
        end

      {:error, %Error{message: m}} ->
        {:error, "no callback secret: #{m}"}
    end
  end

  @doc "The `ket-signature` value: `t=<ts>,v1=<hex HMAC-SHA256(secret, \"<ts>.<body>\")>`."
  @spec sign(String.t(), integer(), iodata()) :: String.t()
  def sign(secret, ts, body) do
    mac = :crypto.mac(:hmac, :sha256, secret, [Integer.to_string(ts), ".", body])
    "t=#{ts},v1=" <> Base.encode16(mac, case: :lower)
  end

  @doc "The environment's callback signing secret (project secret `ai_callback_secret`), created on first use."
  @spec callback_secret(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def callback_secret(org_id, project_id, env_id) do
    case Secrets.value(project_id, env_id, @secret) do
      {:ok, v} ->
        {:ok, v}

      {:error, %Error{code: :not_found}} ->
        v = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

        # a concurrent first use may win the create; the read below returns whichever value is current
        _ =
          case Secrets.get(project_id, @secret) do
            {:ok, _} ->
              Secrets.rotate(project_id, @secret, env_id, v, "system")

            {:error, _} ->
              Secrets.create(
                %{org_id: org_id, project_id: project_id},
                %{
                  name: @secret,
                  description: "signs AI video job callbacks (ket-signature)",
                  values: %{env_id => v}
                },
                "system"
              )
          end

        Secrets.value(project_id, env_id, @secret)

      e ->
        e
    end
  end
end
