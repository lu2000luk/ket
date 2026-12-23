defmodule Ket.Cloudflare.Logpush do
  @moduledoc """
  Logpush to Ket (28 §10-§11): what `KetWeb.Edge.Logpush` does with a `POST /logpush/v1/<dataset>`. The bound key names
  the job (`Ket.Cloudflare.LogpushJob`); `open/1`, `feed/2` and `finish/1` take the body as it arrives, so a body of
  any size needs a few MiB:

  1. gzip (or plain) bytes are inflated piece by piece, up to `KET_LOGPUSH_MAX_BODY_MB` and a ratio of
     `KET_LOGPUSH_MAX_RATIO` to 1;
  2. lines (NDJSON, at most 1 MiB each, `KET_LOGPUSH_MAX_LINES`) fill a chunk of 2,000 lines or 2 MiB;
  3. a chunk is mapped (`Ket.Cloudflare.Logpush.Mapper`), its rows are appended to the edge WAL, then its digest is
     remembered and its annotations are written.

  **Dedupe** is per chunk (its number and its lines), not per compressed body as 28 §10.3 had it: a body is stored
  while it streams, so its hash is only known at the end. Chunks are cut by lines alone, so Cloudflare's retry of a body
  Ket stored completely or half gives the same chunks and writes only what is missing. A chunk of several WAL records
  that stops half-way writes its edge rows again (their tables replace by ray id) and of its logs the missing records.

  **Answers**: Cloudflare drops what a failing job could not deliver, so a line Ket cannot read is counted on the job
  (`rejected`, `last_error`), not refused. `unavailable` comes only from a WAL that sheds (`admit/0`, before the body
  is read) or stops taking data.

  **Validation and ownership** (§10.2): a body of one line `{"content": "tests"}` is Cloudflare's test upload and one
  of a lone token its ownership file, kept on the job for 10 minutes. Neither writes a row.

  **Events** (`zaraz_events`, only when an admin makes such a job): product events with `source` `import:cloudflare_zaraz`
  through `Ket.Ingest.ingest_internal/3`. One that Ket's SDK sent too (same user and name within 2 s, 12 §9.4) is left
  out, and a repeated record has the same event id.

  **Workers in audit logs**: a change of a worker that a connection tracks in this env gets no annotation of its own; the
  poller reads its deployments at once and annotates those (`Ket.Cloudflare.Deploys`).

  **Edge rows** (`http_requests`, and `firewall_events` whose rule ended the request): one with a kept trace of the ray
  id (`Ket.Traces.Edge`) takes the trace's request, user and env (of the same org); the others are written when they are
  an error, a block or a worker failure, or for `edge_mode` `all`, at most `KET_LOGPUSH_EDGE_ROWS_PER_S` per env.
  """
  alias Ket.Annotations
  alias Ket.Cloudflare
  alias Ket.Cloudflare.{BoundKey, Dedupe, Deploys, Exceptions, LogpushJob, LogpushJobs, State}
  alias Ket.Cloudflare.Logpush.{Datasets, Mapper}
  alias Ket.Compliance.PII
  alias Ket.{Error, Keys, Tenancy}
  alias Ket.Ingest.{EnvConfig, RateLimit, WAL}
  alias Ket.Integrations.Imports
  alias Ket.Otel
  alias Ket.Otel.Normalize
  alias Ket.Otel.Settings, as: OtelSettings
  alias Ket.Traces.Edge
  alias Ket.Traces.Settings, as: TraceSettings
  alias Ket.Traces.Store

  require Logger

  @binding "cloudflare_logpush"
  @max_line 1_048_576
  @chunk_lines 2_000
  @chunk_bytes 2 * 1_048_576
  # one WAL record stays far below the log's 16 MiB: a line of many small logs grows when it is mapped
  @max_append 8 * 1_048_576
  # small bodies of repeated lines compress well; the ratio is only a sign of a bomb once it costs something
  @ratio_from 8 * 1_048_576
  # a kept trace starts within this of the request Cloudflare saw
  @match_slack_ms 600_000
  @zero <<0::128>>
  @token ~r/\A[A-Za-z0-9_\-.=+\/]{20,8192}\z/

  # --- before the body ----------------------------------------------------------------------------------------------

  @doc """
  The job of a request to `/logpush/v1/<dataset>`: 401 for a key that is not a Logpush job's or whose job is gone, 404
  when the key belongs to a job of another dataset (it would be read with the wrong mapper) or Ket has no mapper.
  """
  @spec authenticate(term(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, Error.t()}
  def authenticate(token, dataset, ip) do
    with {:ok, %{binding: %{"kind" => @binding, "id" => id}} = auth} <-
           Keys.authenticate_bound(token, ip),
         {:ok, job} <- LogpushJobs.fetch(id) do
      with {:ok, _} = ok <- job(auth, job, dataset), :ok <- sender(id, ip), do: ok
    else
      {:error, _} = e ->
        e

      _ ->
        {:error,
         Error.new(
           :unauthenticated,
           "This path needs the key of a Logpush job in the Authorization header. cloudflare_logpush.create issues " <>
             "one inside destination_conf."
         )}
    end
  end

  defp sender(id, ip) do
    with {:error, e} <- BoundKey.from_cloudflare(ip) do
      State.error(id, e.message)
      {:error, e}
    end
  end

  defp job(%{env_id: env} = auth, %LogpushJob{env_id: env, dataset: dataset} = job, dataset),
    do: {:ok, Map.put(auth, :job, job)}

  defp job(%{env_id: env}, %LogpushJob{env_id: env} = job, dataset) do
    e =
      Error.new(
        :not_found,
        if(Datasets.get(dataset),
          do:
            "This key belongs to a job of the dataset #{job.dataset}, and the request went to #{shown(dataset)}. ",
          else: "Ket does not take the dataset #{shown(dataset)}. "
        ) <> "Set the job's destination to #{LogpushJobs.endpoint(job.dataset)} at Cloudflare.",
        %{reason: "wrong_dataset", dataset: job.dataset}
      )

    State.error(job.id, e.message)
    {:error, e}
  end

  defp job(_auth, _gone, _dataset),
    do: {:error, Error.new(:unauthenticated, "This Logpush job was deleted in Ket.")}

  defp shown(dataset), do: dataset |> String.slice(0, 64) |> inspect()

  @doc "Refuses while the WAL sheds load, before a body is read: Cloudflare sends it again."
  @spec admit() :: :ok | {:error, Error.t()}
  def admit, do: if(WAL.pressure() == :ok, do: :ok, else: overloaded())

  defp overloaded,
    do:
      {:error,
       Error.new(:unavailable, "Ket is over its write limit right now. Try again.", %{
         retry_after: 5
       })}

  # --- the body -----------------------------------------------------------------------------------------------------

  @doc "Starts a body of the request authenticated as `auth`."
  @spec open(map()) :: {:ok, map()} | {:error, Error.t()}
  def open(%{job: job} = auth) do
    case EnvConfig.fetch(job.env_id) do
      {:ok, cfg} ->
        {:ok,
         %{
           job: job,
           org_id: auth.org_id,
           cfg: cfg,
           dataset: Datasets.get(job.dataset),
           match_opts: Keyword.get(Application.get_env(:ket, __MODULE__, []), :read, []),
           match?: true,
           z: nil,
           format: nil,
           head: "",
           bytes_in: 0,
           bytes_out: 0,
           carry: "",
           skipping: false,
           chunk: [],
           chunk_n: 0,
           chunk_bytes: 0,
           index: 0,
           lines: 0,
           stats: %{},
           bad: %{},
           unmarked: %{}
         }}

      {:error, _} ->
        {:error,
         Error.new(
           :unavailable,
           "Ket cannot read this environment's settings right now. Try again.",
           %{
             retry_after: 5
           }
         )}
    end
  end

  @doc "Takes the next bytes of the body. After an error the caller stops reading; what was stored stays."
  @spec feed(map(), binary()) :: {:ok, map()} | {:error, Error.t()}
  def feed(%{format: nil} = st, data) do
    case st.head <> data do
      <<0x1F, 0x8B, _::binary>> = head ->
        z = :zlib.open()
        # gzip, and a body of several gzip members is read to its end
        :ok = :zlib.inflateInit(z, 31, :reset)
        feed(%{st | format: :gzip, z: z, head: ""}, head)

      head when byte_size(head) >= 2 ->
        feed(%{st | format: :plain, head: ""}, head)

      head ->
        {:ok, %{st | head: head}}
    end
  end

  def feed(%{format: :plain} = st, data),
    do: inflated(%{st | bytes_in: st.bytes_in + byte_size(data)}, data)

  def feed(%{format: :gzip} = st, data) do
    st = %{st | bytes_in: st.bytes_in + byte_size(data)}
    inflate(st, safe_inflate(st.z, data))
  end

  defp inflate(st, {:error, _} = e), do: failed(st, e)

  defp inflate(st, {more, out}) do
    with {:ok, st} <- inflated(st, IO.iodata_to_binary(out)) do
      if more == :continue, do: inflate(st, safe_inflate(st.z, [])), else: {:ok, st}
    end
  end

  defp safe_inflate(z, data) do
    :zlib.safeInflate(z, data)
  rescue
    ErlangError ->
      {:error, Error.new(:invalid_input, "The body is not valid gzip.", %{reason: "bad_gzip"})}
  end

  defp inflated(st, "" = _nothing), do: {:ok, st}

  defp inflated(st, bin) do
    st = %{st | bytes_out: st.bytes_out + byte_size(bin)}
    max = Cloudflare.setting(:logpush_max_body_mb)
    ratio = Cloudflare.setting(:logpush_max_ratio)

    cond do
      st.bytes_out > max * 1_048_576 ->
        failed(
          st,
          too_large(
            "The body is larger than #{max} MB. Set max_upload_bytes of the job at Cloudflare to at most " <>
              "#{max * 1_000_000}, or raise KET_LOGPUSH_MAX_BODY_MB."
          )
        )

      st.bytes_out > @ratio_from and st.bytes_out > st.bytes_in * ratio ->
        failed(
          st,
          too_large(
            "The body expands more than #{ratio} times, which log lines rarely do. If it is really Cloudflare's, " <>
              "raise KET_LOGPUSH_MAX_RATIO."
          )
        )

      true ->
        split(st, bin)
    end
  end

  defp too_large(message), do: {:error, Error.new(:payload_too_large, message)}

  # --- lines --------------------------------------------------------------------------------------------------------

  # inside a line that is over the limit: drop bytes until it ends
  defp split(%{skipping: true} = st, bin) do
    case :binary.split(bin, "\n") do
      [_] -> {:ok, st}
      [_, rest] -> split(%{st | skipping: false}, rest)
    end
  end

  defp split(st, bin) do
    case :binary.split(bin, "\n") do
      [part] ->
        carry = st.carry <> part

        if byte_size(carry) > @max_line,
          do: {:ok, bad(%{st | carry: "", skipping: true, lines: st.lines + 1}, :long_line)},
          else: {:ok, %{st | carry: carry}}

      [part, rest] ->
        with {:ok, st} <- line(%{st | carry: ""}, st.carry <> part), do: split(st, rest)
    end
  end

  defp line(st, line) do
    line = String.trim_trailing(line, "\r")
    max = Cloudflare.setting(:logpush_max_lines)

    cond do
      line == "" ->
        {:ok, st}

      st.lines >= max ->
        failed(
          st,
          too_large(
            "The body has more than #{max} lines. Set max_upload_records of the job at Cloudflare to at most " <>
              "#{max}, or raise KET_LOGPUSH_MAX_LINES."
          )
        )

      byte_size(line) > @max_line ->
        {:ok, bad(%{st | lines: st.lines + 1}, :long_line)}

      true ->
        with {:ok, st} <- room(st), do: {:ok, add(st, line)}
    end
  end

  # a full chunk goes out when the next line comes, so `finish/1` still has the only line of a test upload
  defp room(%{chunk_n: n, chunk_bytes: b} = st) when n >= @chunk_lines or b >= @chunk_bytes,
    do: store(st)

  defp room(st), do: {:ok, st}

  defp add(st, line),
    do: %{
      st
      | lines: st.lines + 1,
        chunk: [line | st.chunk],
        chunk_n: st.chunk_n + 1,
        chunk_bytes: st.chunk_bytes + byte_size(line)
    }

  defp bad(st, reason), do: %{st | bad: Map.update(st.bad, reason, 1, &(&1 + 1))}

  # --- the end ------------------------------------------------------------------------------------------------------

  @doc """
  Ends the body: stores the last chunk, adds the counters to the job and marks it verified. `{:ok, summary}` with
  `kind` (`:validation`, `:ownership` or `:data`) and, for data, `lines`, `stored` and `rejected`.
  """
  @spec finish(map()) :: {:ok, map()} | {:error, Error.t()}
  def finish(st) do
    with {:ok, st} <- if(st.format == nil and st.head != "", do: feed_short(st), else: {:ok, st}),
         {:ok, st} <- whole(st),
         {:ok, st} <- line(%{st | carry: ""}, st.carry) do
      case {st.lines, st.chunk} do
        {1, [line]} -> single(st, line)
        _ -> data(st)
      end
    end
  after
    close(st)
  end

  # a body of one byte
  defp feed_short(st), do: feed(%{st | format: :plain, head: ""}, st.head)

  # a gzip stream cut short raises at the end
  defp whole(%{format: :gzip, z: z} = st) do
    :zlib.inflateEnd(z)
    {:ok, st}
  rescue
    ErlangError ->
      failed(
        st,
        {:error,
         Error.new(:invalid_input, "The gzip body ends too early.", %{reason: "bad_gzip"})}
      )
  end

  defp whole(st), do: {:ok, st}

  @doc "Frees what an unfinished body holds."
  @spec close(map()) :: :ok
  def close(%{z: nil}), do: :ok

  def close(%{z: z}) do
    :zlib.close(z)
  rescue
    # already closed
    ErlangError -> :ok
  end

  defp single(st, line) do
    case Jason.decode(line) do
      # the test upload of https://developers.cloudflare.com/logs/logpush/logpush-job/enable-destinations/http/
      {:ok, %{"content" => c} = m} when map_size(m) == 1 and c in ["test", "tests"] ->
        accepted(st, :validation)

      {:ok, %{"content" => token} = m} when map_size(m) == 1 and is_binary(token) ->
        ownership(st, token)

      {:error, _} ->
        if line =~ @token, do: ownership(st, line), else: data(st)

      _ ->
        data(st)
    end
  end

  defp ownership(st, token) do
    if token =~ @token do
      LogpushJobs.ownership(st.job, token)
      accepted(st, :ownership)
    else
      data(st)
    end
  end

  defp accepted(st, kind) do
    State.count(st.job.id, %{requests: 1, bytes: st.bytes_in})
    LogpushJobs.verified(st.job)
    {:ok, %{kind: kind}}
  end

  defp data(st) do
    with {:ok, st} <- store(st) do
      if message = left_out(st), do: State.error(st.job.id, message)
      count(st)
      State.delivered(st.job.id)
      LogpushJobs.verified(st.job)

      {:ok,
       %{
         kind: :data,
         lines: st.lines,
         stored: st.stats[:items] || 0,
         rejected: rejected(st)
       }}
    end
  end

  defp rejected(st), do: st.bad |> Map.values() |> Enum.sum()

  defp count(st) do
    State.count(
      st.job.id,
      Map.merge(st.stats, %{requests: 1, bytes: st.bytes_in, rejected: rejected(st)})
      |> Map.update(:deduped, 0, &min(&1, 1))
    )
  end

  defp failed(st, {:error, e} = error) do
    count(st)
    State.error(st.job.id, e.message)
    close(st)
    error
  end

  @bad_text %{
    long_line: "longer than 1 MiB",
    bad_line: "not JSON (the job's output type must be ndjson)",
    unmapped: "in a shape Ket cannot read",
    no_time: "without a usable timestamp",
    no_ray_id: "without a ray id",
    pii_dropped: "dropped by the PII policy",
    event_refused: "refused as events (ingest.list_warnings says why)",
    dsr_suppressed: "of erased subjects"
  }

  defp left_out(st) do
    case Enum.reject([bad_message(st), unmarked_message(st.unmarked)], &is_nil/1) do
      [] -> nil
      parts -> Enum.join(parts, " ")
    end
  end

  defp unmarked_message(unmarked) do
    parts =
      for {k, n} <- Enum.sort(unmarked), n > 0 do
        case k do
          :failed ->
            "#{n} annotations could not be written; the reason is in Ket's log."

          :over ->
            "#{n} changes got no annotation (their logs are stored): raise KET_LOGPUSH_MAX_ANNOTATIONS."
        end
      end

    if parts != [], do: Enum.join(parts, " ")
  end

  defp bad_message(%{bad: bad}) when bad == %{}, do: nil

  defp bad_message(st) do
    reasons =
      st.bad
      |> Enum.sort()
      |> Enum.map_join(", ", fn {k, n} -> "#{n} #{@bad_text[k] || k}" end)

    "Ket left out #{rejected(st)} of #{st.lines} records: #{reasons}."
  end

  # --- a chunk ------------------------------------------------------------------------------------------------------

  defp store(%{chunk: []} = st), do: {:ok, st}

  defp store(st) do
    lines = Enum.reverse(st.chunk)

    digest =
      :sha256
      |> :crypto.hash_init()
      |> :crypto.hash_update(<<st.index::32>>)
      |> then(&Enum.reduce(lines, &1, fn l, h -> :crypto.hash_update(h, [l, ?\n]) end))
      |> :crypto.hash_final()

    st = %{st | chunk: [], chunk_n: 0, chunk_bytes: 0, index: st.index + 1}

    if Dedupe.seen?(st.job.id, digest) do
      {:ok, stat(st, :deduped, 1)}
    else
      {records, st} = decode(lines, st)
      {logs, edge, changes, st} = rows(records, st)
      events = Enum.flat_map(records, &(&1[:events] || []))

      # logs last and part by part: no table replaces a log written twice
      with :ok <- append_edge(edge),
           :ok <- append_logs(logs, st.job, digest),
           {:ok, st} <- capture(events, st) do
        Dedupe.remember(st.job.id, digest)
        Exceptions.seen(st.job.env_id, logs, "logpush")
        st = annotate(changes, st)
        {:ok, stat(st, :items, length(logs) + edge_count(edge))}
      else
        {:error, _} -> failed(st, overloaded())
      end
    end
  end

  @zaraz "import:cloudflare_zaraz"

  defp capture([], st), do: {:ok, st}

  defp capture(events, st) do
    {events, twins} = Imports.Dedupe.drop(st.job.env_id, Enum.map(events, &event(&1, st.job)))
    sender = %{type: "imports", ids: List.wrap(st.job.integration_id)}
    opts = [trust_timestamps: true, source: @zaraz, sender: sender]

    events
    |> Enum.chunk_every(1_000)
    |> Enum.reduce_while({:ok, stat(st, :sampled, twins)}, fn chunk, {:ok, st} ->
      case Ket.Ingest.ingest_internal(st.job.env_id, %{"events" => chunk}, opts) do
        {:ok, r} ->
          st = stat(st, :items, r[:accepted] || 0)
          {:cont, {:ok, bad(st, :event_refused, length(r[:rejected] || []))}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp event(e, job) do
    {id, e} = Map.pop!(e, "id")
    e = Map.put(e, "uuid", Imports.uuid(job.id, id))

    if job.integration_id,
      do: put_in(e, ["properties", "$import_integration"], job.integration_id),
      else: e
  end

  defp edge_count(edge), do: Enum.sum_by(edge, fn {_, entries} -> length(entries) end)

  defp stat(st, key, n), do: %{st | stats: Map.update(st.stats, key, n, &(&1 + n))}

  defp decode(lines, st) do
    {records, st} =
      Enum.reduce(lines, {[], st}, fn line, {acc, st} ->
        with {:ok, %{} = record} <- Jason.decode(line),
             {:ok, mapped} <- map(record, st) do
          {[mapped | acc], st}
        else
          {:error, reason} when is_atom(reason) -> {acc, bad(st, reason)}
          _ -> {acc, bad(st, :bad_line)}
        end
      end)

    {Enum.reverse(records), st}
  end

  # one record must not fail the upload: Cloudflare would send the same bytes again and then drop them all
  defp map(record, st) do
    Mapper.record(st.dataset, record, st.cfg.privacy)
  rescue
    # the message may quote the record
    e ->
      Logger.warning("Logpush #{st.job.id}: a record was not read: #{inspect(e.__struct__)}")
      {:error, :unmapped}
  end

  # the logs, the edge rows as `[{env_id, entries}]`, the annotations to write, and the state with what was left out
  defp rows(records, st) do
    {logs, st} = records |> Enum.flat_map(& &1.logs) |> logs(st)
    {edge, st} = for(%{edge: %{} = e} <- records, do: e) |> edge(st)
    groups = st.job.annotate
    changes = for %{change: %{group: g} = c} <- records, g in groups, do: c

    {logs, edge |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.to_list(), changes, st}
  end

  defp append_edge(edge) do
    parts = for {env, entries} <- edge, part <- parts(entries), do: {env, part}
    each_ok(parts, fn {env, part} -> WAL.append(env, part) end)
  end

  defp append_logs([], _job, _digest), do: :ok

  defp append_logs(logs, job, digest) do
    case parts(logs) do
      # the chunk's own digest is enough
      [_] ->
        WAL.append(job.env_id, logs)

      parts ->
        parts
        |> Enum.map_reduce(0, fn part, from ->
          n = length(part)
          {{:crypto.hash(:sha256, [digest, <<from::32, n::32>>]), part}, from + n}
        end)
        |> elem(0)
        |> each_ok(&append_part(&1, job))
    end
  end

  defp append_part({digest, part}, job) do
    if Dedupe.seen?(job.id, digest) do
      :ok
    else
      with :ok <- WAL.append(job.env_id, part), do: Dedupe.remember(job.id, digest)
    end
  end

  defp each_ok(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # the entries of one WAL record each
  defp parts([_, _ | _] = entries) do
    if :erlang.external_size(entries) > @max_append do
      {a, b} = Enum.split(entries, div(length(entries), 2))
      parts(a) ++ parts(b)
    else
      [entries]
    end
  end

  defp parts(entries), do: [entries]

  # --- logs ---------------------------------------------------------------------------------------------------------

  defp logs([], st), do: {[], st}

  defp logs(logs, st) do
    # a chunk is bounded here, not by the receiver's per-request limit
    settings = st.cfg.otel |> OtelSettings.effective() |> Map.put("max_items", length(logs))
    ctx = Otel.ctx(%{env_id: st.job.env_id, kind: :sk}, st.cfg, settings, :json)
    result = Normalize.run(:logs, Mapper.request(logs), ctx)

    marks = %{
      source: "cloudflare:logpush",
      integration_id: integration_bin(st.job.integration_id)
    }

    st = Enum.reduce(result.reasons, st, fn {k, n}, st -> bad(st, k, n) end)
    {Enum.map(result.entries, fn {k, c} -> {k, Map.merge(c, marks)} end), st}
  end

  defp bad(st, _reason, 0), do: st
  defp bad(st, reason, n), do: %{st | bad: Map.update(st.bad, reason, n, &(&1 + n))}

  defp integration_bin(id) do
    case Ket.ID.decode(id, "int") do
      {:ok, bin} -> bin
      :error -> @zero
    end
  end

  # --- edge rows ----------------------------------------------------------------------------------------------------

  defp edge([], st), do: {[], st}

  defp edge(edges, st) do
    edges = Enum.uniq_by(edges, & &1.columns.edge_request_id)
    {from, to} = edges |> Enum.map(& &1.columns.ts) |> Enum.min_max()
    window = {from - @match_slack_ms, to + @match_slack_ms}
    edges = absent(edges, window, st)
    {matches, st} = matches(edges, window, st)

    {matched, rest} =
      edges
      |> Enum.map(&{&1, Enum.find_value(&1.ids, fn id -> matches[id] end)})
      |> Enum.split_with(fn {_, t} -> t end)

    {keep, left} = Enum.split_with(rest, fn {e, _} -> e.keep? or st.job.edge_mode == :all end)
    {keep, st} = within_rate(keep, stat(st, :sampled, length(left)))

    Enum.flat_map_reduce(matched ++ keep, {%{}, st}, fn {e, t}, {envs, st} ->
      env = (t && t.env) || st.job.env_id
      envs = Map.put_new_lazy(envs, env, fn -> env_ctx(env, st) end)

      case columns(e, t, envs[env]) do
        nil -> {[], {envs, bad(st, :pii_dropped)}}
        columns -> {[{env, {:edge_http_log, columns}}], {envs, st}}
      end
    end)
    |> then(fn {rows, {_, st}} -> {rows, st} end)
  end

  # the kept traces of the ray ids; while the analytics database is away rows are stored as if there were none
  defp matches(_edges, _window, %{match?: false} = st), do: {%{}, st}

  defp matches(edges, {from, to}, st) do
    case Edge.match(Enum.flat_map(edges, & &1.ids), from, to, st.match_opts) do
      {:ok, found} ->
        ours =
          for env <- found |> Map.values() |> Enum.map(& &1.env) |> Enum.uniq(),
              env == st.job.env_id or env == Store.instance_env() or org(env) == st.org_id,
              into: MapSet.new(),
              do: env

        {Map.filter(found, fn {_, t} -> MapSet.member?(ours, t.env) end), st}

      {:error, _} ->
        Logger.warning(
          "Logpush #{st.job.id}: request traces not read, edge rows stored without them"
        )

        {%{}, %{st | match?: false}}
    end
  end

  defp org(env_id) do
    with %{project_id: pid} <- Tenancy.get_environment(env_id),
         %{org_id: org} <- Tenancy.get_project(pid),
         do: org
  end

  # a blocked request seen in firewall_events gets a row only while http_requests has not brought the fuller one
  defp absent(edges, window, st) do
    case for %{if_absent?: true} = e <- edges, do: e.columns.edge_request_id do
      [] ->
        edges

      ids ->
        stored = stored(ids, window, st)
        Enum.reject(edges, &MapSet.member?(stored, &1.columns.edge_request_id))
    end
  end

  @doc false
  def stored_sql do
    """
    SELECT edge_request_id FROM edge_http_logs
    WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
      AND edge_request_id IN {ids:Array(String)}
    """
  end

  defp stored(_ids, _window, %{match?: false}), do: MapSet.new()

  defp stored(ids, {from, to}, st) do
    params = %{"ids" => ids, "from" => from, "to" => to}

    case Ket.Analytics.query({stored_sql(), params},
           conn: Keyword.get(st.match_opts, :conn, :read)
         ) do
      {:ok, %{rows: rows}} -> MapSet.new(rows, &hd/1)
      {:error, _} -> MapSet.new()
    end
  catch
    :exit, _ -> MapSet.new()
  end

  # shortcut: over the limit the whole chunk's rows are left out, not a share of them; sample inside the chunk if an
  # env runs at the limit for long
  defp within_rate([], st), do: {[], st}

  defp within_rate(edges, st) do
    rate = Cloudflare.setting(:logpush_edge_rows_per_s)
    n = length(edges)

    # a body carries up to a minute of requests or more
    case RateLimit.check_bucket(
           {:logpush_edge, st.job.env_id},
           n,
           {rate, max(rate * 60, @chunk_lines)}
         ) do
      :ok -> {edges, st}
      {:error, _} -> {[], stat(st, :limited, n)}
    end
  end

  defp env_ctx(env, st) do
    cfg =
      cond do
        env == st.job.env_id -> st.cfg
        match?({:ok, _}, c = EnvConfig.fetch(env)) -> elem(c, 1)
        true -> EnvConfig.default()
      end

    ttl = TraceSettings.compiled(if env == Store.instance_env(), do: nil, else: env)
    %{privacy: cfg.privacy, policy: cfg.pii_policy, ttl_days: ttl.ttl_days}
  end

  defp columns(e, trace, ctx) do
    {ip, _geo} = Store.privacy(%{"request.ip" => e.columns.ip}, ctx.privacy)
    text = Map.take(e.columns, [:path, :user_agent, :response_details])
    {text, findings} = PII.scrub(text, :event_props, ctx.policy)

    if PII.drop_event?(findings) do
      nil
    else
      # a value the policy drops is missing in `text`
      e.columns
      |> Map.merge(%{path: "", user_agent: "", response_details: ""})
      |> Map.merge(text)
      |> Map.merge(%{
        ip: ip,
        request_id: if(trace, do: trace.request_id, else: @zero),
        user_id: if(trace, do: trace.user_id, else: @zero),
        retention_days: if(trace, do: trace.retention_days, else: ctx.ttl_days),
        edge_only: if(trace, do: 0, else: 1)
      })
    end
  end

  # --- annotations --------------------------------------------------------------------------------------------------

  # at most KET_LOGPUSH_MAX_ANNOTATIONS per chunk, so a bulk change of a zone does not fill the charts; the logs have
  # them all, and the job's last_error says how many were left out
  defp annotate([], st), do: st

  defp annotate(changes, st) do
    changes = tracked(changes, st.job.env_id)
    {take, over} = Enum.split(changes, Cloudflare.setting(:logpush_max_annotations))
    project_id = project_id(st)
    failed = Enum.count(take, &(mark(&1, project_id, st) != :ok))
    counts = %{over: length(over), failed: failed}
    %{st | unmarked: Map.merge(st.unmarked, counts, fn _, a, b -> a + b end)}
  end

  # the deployment itself becomes the annotation of a worker the poller follows
  defp tracked(changes, env_id) do
    case for %{script: s} when is_binary(s) <- changes, uniq: true, do: s do
      [] ->
        changes

      scripts ->
        followed = Deploys.hint(env_id, scripts)
        Enum.reject(changes, &(&1.script in followed))
    end
  rescue
    # the app DB is away: they are annotated, or counted as failed, one by one
    _ -> changes
  end

  defp project_id(st) do
    case Tenancy.get_environment(st.job.env_id) do
      %{project_id: id} -> id
      nil -> nil
    end
  rescue
    # the app DB is away: every annotation fails and is counted
    _ -> nil
  end

  # the audit log itself is stored: an annotation that fails takes neither the others nor the upload with it
  defp mark(c, project_id, st) do
    attrs = %{
      kind: c.kind,
      source_ref: c.source_ref,
      env_id: st.job.env_id,
      starts_at: DateTime.from_unix!(c.ms * 1000, :microsecond),
      text: c.text,
      tags: c.tags
    }

    case Annotations.upsert_auto(project_id, attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> unmarked(st, inspect(reason))
    end
  rescue
    e -> unmarked(st, Exception.message(e))
  end

  defp unmarked(st, why) do
    Logger.warning("Logpush #{st.job.id}: annotation not written: #{why}")
    :error
  end
end
