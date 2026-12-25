defmodule Ket.Crashes.Ingest do
  @moduledoc """
  The crash envelope edge path (06 §2.3), behind `POST /i/v1/envelope` and the Sentry routes:

      key auth (header / query before the body; else the envelope header `dsn`)
        → crash bucket per env (`Ket.Ingest.RateLimit.check_crash/2`)
        → `Ket.Crashes.Envelope` over the body chunks (attachments streamed to `Ket.Crashes.Spool`)
        → `Ket.Crashes.Normalize` (in a heap-capped process) → consent (identifiers) → PII scrub → `event_id` dedupe
        → `Ket.Ingest.WAL.append/2` of `{:crash_raw, record}` (group commit) → 200

  `read/3` is the part that reads the body (the router runs it under the body deadline); `accept/1` normalizes and
  appends. One crash (an `event` or `ket.crash` item) per envelope, as in Sentry: it costs one token. Feedback
  items (`ket.feedback`, Sentry `feedback` / `user_report`) go to `Ket.Feedback.Ingest` with the envelope's
  attachments (a screenshot leaves the crash's attachments) and the crash's event id (the crash dialog link).

  The WAL record (`t:wal_entry/0`) is what `Ket.Ingest.Rows` writes to `crash_occurrences`: the row's columns,
  computed here, and the normalized event as zstd JSON (`payload`). The `Ket.Ingest.Batcher` of
  `crash_occurrences` is the registered WAL consumer: its `prepare` step is the processing pipeline
  (`Ket.Crashes.Pipeline`, grouping and issues, #87), and it checkpoints only after the ClickHouse insert.

  Session items (`session`, `sessions`, `ket.session`) become `{:crash_session, columns}` entries
  (`Ket.Crashes.Sessions`, release health) in their own append, identifiers subject to the same consent check; a
  failed append drops them with the `session_dropped` warning, never the crash.

  PII (06 §5.4.2): the env's policy (`Ket.Ingest.EnvConfig` `pii_policy`, the strict default when the config is
  unavailable) scrubs the breadcrumbs (context `breadcrumbs`) and the rest of the event (`crash`) with
  `Ket.Compliance.PII`, before the dedupe, the WAL and the live tail; structural fields (ids, stack symbols, debug
  images, versions, the consent-handled `user`) are not scanned. `flag_only` findings set `pii_detected` (detector
  names), a `drop_event` rule drops the crash (warning `pii_dropped`, its attachments discarded). Findings are
  counted and sampled (`Ket.Compliance.PII.Findings`, ref = the event id).

  The DSR suppression check (`Ket.Compliance.Suppression.drop?/4`, 06 §5.6.5) drops the crash of an erased or
  objecting subject (warning `dsr_suppressed`) before the PII scrub. The `client` (06 §2.11, #88): the key's bound
  client, else the payload's slug when the key may claim it (an unbound `ket_pk_` only clients whose platform has
  category `client`); `client_id` is the zero UUID when there is none.
  """

  alias Ket.Compliance.{Consent, PII, Suppression}
  alias Ket.Compliance.PII.{Findings, Policy}
  alias Ket.Crashes.{Envelope, IssueWriter, Normalize, Sessions, Settings, Spool}
  alias Ket.Error
  alias Ket.Feedback.Ingest, as: FeedbackIngest
  alias Ket.Ingest.{Dedup, EnvConfig, RateLimit, Tail, WAL}

  @retry_after_wal 5
  @retry_after_pressure 30
  # the crash_occurrences default (06 §5.5.1) when the env config cannot be loaded
  @retention_days 90
  # decode + normalize of a ≤ 1 MiB item; deep or wide JSON is killed, not grown without bound
  @max_heap_words 8_000_000
  # structure, not content: never scanned for PII (stack symbols, ids, versions; `user` is consent-handled). The
  # top-level fields only at the top; the rest anywhere except inside free-form app data (`extra`, `tags`, `data`)
  @scan_opts [
    top_skip:
      ~w(event_id timestamp platform handled release dist fingerprint debug_meta user session_id sdk ai),
    skip:
      ~w(abs_path filename function module package raw_function symbol debug_id instruction_addr symbol_addr
             image_addr addr_mode lineno colno in_app mechanism thread_id id crashed current type category name level
             version kernel_version build app_version app_build ts),
    free: ~w(extra tags data request)
  ]
  @store_prefix ~s({}\n{"type":"event"}\n)

  @typedoc """
  `kind`: `:ket` (`/i/v1/envelope`), `:sentry` (`/api/<n>/envelope/`) or `:store` (legacy `/api/<n>/store/`: the body
  is one event). `auth` is `Ket.Ingest.early_auth/2` of the header/query key (nil: none, then the envelope `dsn`).
  """
  @type request :: %{
          required(:kind) => :ket | :sentry | :store,
          required(:auth) => map() | nil,
          required(:ip) => String.t(),
          required(:encoding) => String.t() | nil,
          optional(:user_token) => String.t() | nil,
          optional(:region) => String.t() | nil,
          optional(:gpc) => boolean(),
          optional(:user_agent) => String.t() | nil,
          optional(:import) => boolean()
        }

  @typedoc "Reads the next body chunk: `{:more | :done, chunk, acc}` or `{:error, %Ket.Error{}, acc}`."
  @type reader(acc) :: (acc -> {:more | :done, binary(), acc} | {:error, Error.t(), acc})

  @typedoc "The `crash_raw` WAL entry."
  @type wal_entry :: {:crash_raw, %{columns: map(), payload: binary(), attachments: [map()]}}

  @doc """
  Authenticates, rate-limits and reads the envelope. `{{:ok, received}, acc}` for `accept/1` (`received.drained?` is
  false when the parser stopped early and the rest of the body is unread), or `{{:error, e}, acc}`.
  """
  @spec read(request(), reader(acc), acc) :: {{:ok, map()} | {:error, Error.t()}, acc}
        when acc: var
  def read(req, reader, acc) do
    received_at = System.os_time(:millisecond)
    opts = [sink: Spool, on_header: &on_header(req, &1)]
    opts = if req.kind == :store, do: [prefix: @store_prefix, rest: true] ++ opts, else: opts

    with :ok <- if(req.auth && !req[:import], do: rate(req.auth.env_id), else: :ok),
         {:ok, p} <- Envelope.new(req.encoding, opts) |> parse_error() do
      loop(p, reader, acc, req, received_at)
    else
      {:error, %Error{} = e} -> {{:error, e}, acc}
    end
  end

  defp loop(p, reader, acc, req, received_at) do
    case reader.(acc) do
      {:error, e, acc} ->
        Envelope.discard(p)
        {{:error, e}, acc}

      {more, chunk, acc} ->
        fed(Envelope.feed(p, chunk), more, reader, acc, req, received_at)
    end
  end

  defp fed({:ok, p}, :more, reader, acc, req, received_at) do
    if Envelope.halted?(p),
      do: done(p, acc, req, received_at, false),
      else: loop(p, reader, acc, req, received_at)
  end

  defp fed({:ok, p}, :done, _reader, acc, req, received_at),
    do: done(p, acc, req, received_at, true)

  defp fed({:error, reason, p}, _more, _reader, acc, _req, _received_at) do
    Envelope.discard(p)
    {parse_error({:error, reason}), acc}
  end

  defp done(p, acc, req, received_at, drained?) do
    case Envelope.finish(p) do
      {:ok, result} ->
        {{:ok, %{req: req, result: result, received_at: received_at, drained?: drained?}}, acc}

      error ->
        {parse_error(error), acc}
    end
  end

  # the header carries the key when the request did not: authenticate and rate-limit before any item is read
  # the env's attachment limits ride in the parser ctx (`Ket.Crashes.Envelope`)
  defp on_header(%{auth: %{} = auth}, _header), do: {:ok, with_limits(auth)}

  defp on_header(%{auth: nil} = req, header) do
    with {:ok, auth} <- header |> dsn_key() |> authenticate(req.ip),
         :ok <- rate(auth.env_id),
         do: {:ok, with_limits(auth)}
  end

  defp with_limits(auth), do: Map.put(auth, :attachment_limits, Settings.limits(auth.env_id))

  defp dsn_key(%{"dsn" => dsn}) when is_binary(dsn) and byte_size(dsn) <= 2048 do
    case URI.new(dsn) do
      {:ok, %URI{userinfo: info}} when is_binary(info) -> info |> String.split(":") |> hd()
      _ -> nil
    end
  end

  defp dsn_key(_), do: nil

  defp authenticate(nil, _ip), do: {:error, Error.new(:unauthenticated, "missing or invalid key")}

  defp authenticate(token, ip) do
    case Ket.Keys.authenticate_public(token, ip) do
      {:ok, auth} -> {:ok, auth}
      :error -> {:error, Error.new(:unauthenticated, "missing or invalid key")}
    end
  end

  defp rate(env_id) do
    case RateLimit.check_crash(env_id) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  defp parse_error({:ok, _} = ok), do: ok
  defp parse_error({:error, {:rejected, %Error{} = e}}), do: {:error, e}

  defp parse_error({:error, :payload_too_large}),
    do: {:error, Error.new(:payload_too_large, "the envelope is too large")}

  defp parse_error({:error, :unsupported_codec}),
    do: {:error, Error.new(:unsupported_codec, "unsupported content-encoding")}

  defp parse_error({:error, :invalid_encoding}),
    do: {:error, Error.new(:invalid_frame, "the body does not decompress")}

  defp parse_error({:error, _}),
    do: {:error, Error.new(:invalid_frame, "the body is not a valid envelope")}

  @doc """
  Appends one crash built on the server (a Sentry/GlitchTip import, 12 §10.2) through the same envelope path as an
  SDK's: normalize, consent, DSR suppression, PII, the `event_id` dedupe and the WAL. `event` is a Sentry ingest
  event map; `key_id` names the producer (the integration id). No crash rate bucket: an import run bounds itself.
  Runs where the WAL is (an edge node). `{:ok, response}` as `accept/1`, or `{:error, e}` (503 when shedding).
  """
  @spec import_event(String.t(), map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def import_event(env_id, %{} = event, key_id), do: built(env_id, event, key_id, true)

  @doc """
  `import_event/3` for a crash that happens now (a Cloudflare worker's exception, 28 §19 idea 2): it costs a token of
  the env's crash rate, and a storm of new issues ends in the catch-all issue.
  """
  @spec server_event(String.t(), map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def server_event(env_id, %{} = event, key_id), do: built(env_id, event, key_id, false)

  defp built(env_id, event, key_id, import?) do
    body = [
      Jason.encode!(%{"event_id" => event["event_id"]}),
      ~s(\n{"type":"event"}\n),
      Jason.encode!(event)
    ]

    req = %{
      kind: :sentry,
      auth: %{kind: :sk, env_id: env_id, key_id: key_id},
      ip: "",
      encoding: nil,
      import: import?
    }

    case read(req, fn acc -> {:done, IO.iodata_to_binary(body), acc} end, nil) do
      {{:ok, received}, _} -> accept(received)
      {{:error, e}, _} -> {:error, e}
    end
  end

  @doc """
  Normalizes and appends a read envelope. `{:ok, response}`: `id` (the crash's event id, nil without one),
  `accepted` (0 or 1), `duplicate`, `warnings` (item drops by code) and, when the envelope had feedback items,
  `feedback` (`[%{id, duplicate}]`, `Ket.Feedback.Ingest`). `{:error, e}` for an unavailable WAL, or when the
  envelope holds only feedback and every item was refused (the first item's error: 400, 429 or 503).
  """
  @spec accept(map()) :: {:ok, map()} | {:error, Error.t()}
  def accept(%{req: req, result: result, received_at: received_at}) do
    auth = result.ctx
    {events, others} = Enum.split_with(result.items, &(&1.type in ~w(event ket.crash)))
    {attachments, others} = Enum.split_with(others, &(&1.type == "attachment"))
    {feedback, others} = Enum.split_with(others, &(&1.type in FeedbackIngest.types()))
    for %{type: "client_report"} = item <- others, do: client_report(item)
    sessions = Enum.filter(others, &(&1.type in ~w(session sessions ket.session)))
    warnings = sessions(sessions, req, auth, result.header, received_at, result.warnings)

    # `ket_crash_unsupported_items_total` and the other per-item drops (06 §2.2.1)
    for {code, n} <- warnings,
        do: :telemetry.execute([:ket, :crashes, :items_dropped], %{count: n}, %{reason: code})

    event = normalize(events, result.header, received_at)
    keep? = keep_ids?(req, auth, result.header)
    crash_id = event && event["event_id"]

    {fb, attachments, warnings} =
      feedback(feedback, attachments, auth, req, result.header, keep?, crash_id, warnings)

    case event do
      nil ->
        # attachments need their crash (Sentry's standalone attachments to an earlier event are not supported)
        Envelope.discard(%{items: attachments})

        warnings =
          if events == [], do: warnings, else: Map.update(warnings, :invalid_item, 1, &(&1 + 1))

        warnings = add(warnings, :attachment_dropped, length(attachments))
        id = Normalize.event_id(result.header["event_id"])
        with_feedback({:ok, response(id, 0, false, warnings)}, fb, events == [])

      event ->
        event
        |> admit(keep?, attachments, req, auth, result.header, received_at, warnings)
        |> with_feedback(fb, false)
    end
  end

  # consent, DSR suppression (06 §5.6.5) and the PII scrub (06 §5.4.2), then the WAL; a drop discards the attachments
  defp admit(event, keep?, attachments, req, auth, header, received_at, warnings) do
    event = if keep?, do: event, else: strip(event)

    checked =
      if suppressed?(auth.env_id, event),
        do: {:drop, :dsr_suppressed, event},
        else: scrub(event, auth.env_id)

    case checked do
      {:drop, code, event} ->
        Envelope.discard(%{items: attachments})
        {:ok, response(event["event_id"], 0, false, add(warnings, code, 1))}

      event ->
        commit(event, attachments, req, auth, header, received_at, warnings)
    end
  end

  # feedback items (06 §3.2): their screenshots leave the crash's attachments and the spool once uploaded
  defp feedback([], attachments, _auth, _req, _header, _keep?, _crash_id, warnings),
    do: {nil, attachments, warnings}

  defp feedback(items, attachments, auth, req, header, keep?, crash_id, warnings) do
    ctx = %{
      keep_ids?: keep?,
      user_tokens: [req[:user_token], header["user_token"]],
      crash_id: crash_id,
      attachments: attachments
    }

    {results, used, w} = FeedbackIngest.accept(auth, items, ctx)
    Envelope.discard(%{items: used})
    ids = MapSet.new(used, & &1.ref.id)
    rest = Enum.reject(attachments, &MapSet.member?(ids, &1.ref.id))

    warnings = Map.merge(warnings, w, fn _, a, b -> a + b end)
    refused = for {:error, e} <- results, do: e
    warnings = add(warnings, :feedback_rejected, length(refused))
    {%{results: results, refused: refused}, rest, warnings}
  end

  defp with_feedback(result, nil, _only?), do: result

  # nothing but refused feedback: the first refusal is the answer (a client retries a 429 or 503)
  defp with_feedback({:ok, r}, %{results: rs, refused: refused}, only?) do
    if only? and refused != [] and length(refused) == length(rs),
      do: {:error, hd(refused)},
      else: {:ok, Map.put(r, :feedback, for({:ok, f} <- rs, do: f))}
  end

  defp with_feedback(error, _fb, _only?), do: error

  defp add(w, _code, 0), do: w
  defp add(w, code, n), do: Map.update(w, code, n, &(&1 + n))

  defp response(id, accepted, duplicate, warnings),
    do: %{id: id, accepted: accepted, duplicate: duplicate, warnings: warnings}

  defp commit(event, attachments, req, auth, header, received_at, warnings) do
    id = event["event_id"]
    key = "crash:" <> id

    cond do
      Dedup.seen?(auth.env_id, key) ->
        Envelope.discard(%{items: attachments})
        {:ok, response(id, 0, true, warnings)}

      WAL.pressure() == :high ->
        Envelope.discard(%{items: attachments})

        {:error,
         Error.new(:unavailable, "ingest is shedding load", %{retry_after: @retry_after_pressure})}

      true ->
        refs = Enum.map(attachments, &attachment/1)
        event = Map.put(event, "attachments", Enum.map(refs, &Map.delete(&1, :path)))
        {event, client_id} = client(auth, event)
        record = record(auth, event, refs, verified?(auth, event, req, header), received_at)
        record = put_in(record, [Access.elem(1), :columns, :client_id], client_id)

        # an import keeps its source's grouping past the new-issue storm guard (`Ket.Crashes.Pipeline`)
        record =
          if req[:import], do: put_in(record, [Access.elem(1), :import], true), else: record

        case append(auth.env_id, record, refs) do
          :ok ->
            Dedup.put(auth.env_id, key)
            # the live tail's crashes stream (02 §6.9): nothing happens unless someone watches
            Tail.publish_rows(auth.env_id, "crashes", [Tail.crash_row(record)])

            {:ok, response(id, 1, false, warnings)}

          _ ->
            Envelope.discard(%{items: attachments})

            {:error,
             Error.new(:unavailable, "ingest is unavailable", %{retry_after: @retry_after_wal})}
        end
    end
  end

  # 06 §2.11: a key bound to a client forces it; an unbound sk may name any client of the project, an unbound pk only
  # one whose platform has registry category `client` (a browser cannot claim to be `server`). The payload keeps
  # the resolved slug (nil when none), the row its id.
  defp client(auth, event) do
    case EnvConfig.fetch(auth.env_id) do
      {:ok, cfg} ->
        id = cfg.key_clients[auth[:key_id]] || claim(cfg, auth.kind, cfg.clients[event["client"]])
        {Map.put(event, "client", id && slug(cfg.clients, id)), id || <<0::128>>}

      _ ->
        {Map.put(event, "client", nil), <<0::128>>}
    end
  end

  defp slug(clients, id), do: Enum.find_value(clients, fn {s, b} -> b == id && s end)

  defp claim(_cfg, _kind, nil), do: nil
  defp claim(_cfg, :sk, id), do: id
  defp claim(cfg, _kind, id), do: if(MapSet.member?(cfg.pk_clients, id), do: id)

  # the spooled files' names are durable before the record that references them
  defp append(env_id, record, refs) do
    with :ok <- if(refs == [], do: :ok, else: Spool.sync()), do: WAL.append(env_id, [record])
  end

  defp attachment(%{headers: h, ref: ref}) do
    %{
      "id" => ref.id,
      "name" => header_str(h["filename"], "", 200),
      "content_type" => header_str(h["content_type"], "", 200),
      "attachment_type" => header_str(h["attachment_type"], "event.attachment", 64),
      "size" => ref.size,
      path: ref.path
    }
  end

  # item headers are untrusted JSON: anything but a string is the default
  defp header_str(v, _default, n) when is_binary(v), do: Normalize.cut(v, n)
  defp header_str(_, default, _n), do: default

  # -- normalize in a heap-capped process: a hostile item kills only that process

  defp normalize([], _header, _received_at), do: nil

  defp normalize([%{type: type, payload: payload}], header, received_at) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      :erlang.spawn_opt(
        fn ->
          result =
            case Jason.decode(payload) do
              {:ok, e} -> Normalize.event(e, type, header, received_at)
              _ -> :error
            end

          send(parent, {ref, result})
        end,
        [:monitor, {:max_heap_size, %{size: @max_heap_words, kill: true, error_logger: false}}]
      )

    receive do
      {^ref, result} ->
        Process.demonitor(mon, [:flush])

        case result do
          {:ok, e} -> e
          :error -> nil
        end

      {:DOWN, ^mon, _, ^pid, _} ->
        nil
    end
  end

  # -- release-health sessions (06 §2.7.4): their own WAL entries, best effort (a failed append only warns)

  defp sessions([], _req, _auth, _header, _received_at, warnings), do: warnings

  defp sessions(items, req, auth, header, received_at, warnings) do
    {entries, dropped, releases} =
      Sessions.entries(auth.env_id, items, received_at, keep_ids?(req, auth, header))

    warnings = add(warnings, :session_dropped, dropped)

    cond do
      entries == [] ->
        warnings

      # shed with the crashes (`commit/7`): sessions are best effort
      WAL.pressure() == :high ->
        add(warnings, :session_dropped, length(entries))

      WAL.append(auth.env_id, entries) == :ok ->
        for {v, at} <- releases, do: IssueWriter.release_seen(auth.env_id, v, at)
        warnings

      true ->
        add(warnings, :session_dropped, length(entries))
    end
  end

  # -- consent, PII, suppression (06 §5.3.3, §5.4, §5.6.5)

  defp keep_ids?(req, auth, header) do
    sent =
      case header["consent"] do
        c when is_integer(c) and c in 0..0xFFFF -> c
        _ -> nil
      end

    meta = %{
      env_id: auth.env_id,
      key_kind: auth.kind,
      region: req[:region],
      gpc: req[:gpc] == true,
      ip: req.ip,
      user_agent: req[:user_agent]
    }

    Consent.keep_identifiers?(sent, Consent.config(auth.env_id), meta)
  end

  @doc "The structural-skip options of the crash scan, for `PII.scrub/4` and `PII.mask/3` of a crash event."
  @spec scan_opts() :: keyword()
  def scan_opts, do: @scan_opts

  @doc """
  The PII scrub of a normalized crash under `policy`: `{event, findings}` (breadcrumb paths start with
  `breadcrumbs`). `flag_only` findings set `pii_detected`.
  """
  @spec scrub_event(map(), Policy.t()) :: {map(), [PII.finding()]}
  def scrub_event(event, policy) do
    {crumbs, fb} = PII.scrub(event["breadcrumbs"] || [], :breadcrumbs, policy, @scan_opts)
    {rest, fc} = PII.scrub(Map.delete(event, "breadcrumbs"), :crash, policy, @scan_opts)
    findings = fc ++ for f <- fb, do: %{f | path: ["breadcrumbs" | f.path]}
    event = Map.put(rest, "breadcrumbs", crumbs)

    case PII.flagged(findings) do
      [] -> {event, findings}
      flagged -> {Map.put(event, "pii_detected", flagged), findings}
    end
  end

  defp scrub(event, env_id) do
    policy =
      case EnvConfig.fetch(env_id) do
        {:ok, cfg} -> cfg.pii_policy
        # the config is unavailable: the strict defaults, never an unscrubbed crash
        {:error, _} -> Policy.default()
      end

    {event, findings} = scrub_event(event, policy)
    {crumbs, rest} = Enum.split_with(findings, &match?(["breadcrumbs" | _], &1.path))
    Findings.record(env_id, :crash, event["event_id"], rest)
    Findings.record(env_id, :breadcrumbs, event["event_id"], crumbs)
    if PII.drop_event?(findings), do: {:drop, :pii_dropped, event}, else: event
  end

  defp suppressed?(env_id, %{"user" => u} = e),
    do: Suppression.drop?(env_id, e["timestamp"], u["anonymous_id"], u["app_user_id"])

  defp strip(event),
    do: %{event | "user" => %{"app_user_id" => nil, "anonymous_id" => nil}, "session_id" => nil}

  # 01 §4.7: sk traffic, or a valid Ket user token naming the crash's app user
  defp verified?(%{kind: :sk}, _event, _req, _header), do: true

  defp verified?(auth, %{"user" => %{"app_user_id" => app}}, req, header) when is_binary(app) do
    Enum.any?([req[:user_token], header["user_token"]], fn
      t when is_binary(t) -> Ket.Keys.verify_user_token(auth.env_id, t) == {:ok, app}
      _ -> false
    end)
  end

  defp verified?(_auth, _event, _req, _header), do: false

  defp retention_days(env_id) do
    case EnvConfig.fetch(env_id) do
      {:ok, %{retention: %{"crash_occurrences" => d}}} when is_integer(d) -> min(d, 0xFFFF)
      _ -> @retention_days
    end
  end

  # -- the WAL record: the crash_occurrences columns (0005 + 0066) and the payload

  defp record(auth, e, refs, verified?, received_at) do
    %{"app_user_id" => app, "anonymous_id" => anon} = e["user"]
    top = List.last(e["exception"]) || %{}
    contexts = e["contexts"]

    columns = %{
      ts: dt(e["timestamp"]),
      uuid: uuid_bin(e["event_id"]),
      issue_id: <<0::128>>,
      fingerprint: <<0::128>>,
      user_id: user_id(auth.env_id, anon, app),
      distinct_id: app || anon || "",
      session_id: uuid_bin(e["session_id"]) || <<0::128>>,
      device_id: <<0::128>>,
      client_id: <<0::128>>,
      release: e["release"] || "",
      platform: e["platform"],
      level: e["level"],
      priority: 0,
      handled: bit(e["handled"]),
      exception_type: top["type"] || "",
      message: top["value"] || e["message"] || "",
      frames: Jason.encode!(e["exception"]),
      os: context(contexts, "os", "name"),
      os_version: context(contexts, "os", "version"),
      device_model: context(contexts, "device", "model"),
      app_version: context(contexts, "app", "app_version"),
      country_code: "",
      dump_key: "",
      symbolicated: 0,
      properties: Jason.encode!(e["tags"]),
      received_at: dt(received_at),
      retention_days: retention_days(auth.env_id),
      identity_verified: bit(verified?),
      trace_id: trace_id(contexts)
    }

    {:crash_raw,
     %{
       columns: columns,
       payload: IO.iodata_to_binary(:zstd.compress(Jason.encode!(e))),
       attachments: refs
     }}
  end

  defp bit(true), do: 1
  defp bit(_), do: 0

  defp context(contexts, ctx, key) do
    case contexts[ctx] do
      %{^key => s} when is_binary(s) -> Normalize.cut(s, 200)
      _ -> ""
    end
  end

  # 12 §6.2: the OTel trace of the crash (Sentry `contexts.trace.trace_id`), lowercase hex like `otel_spans`
  defp trace_id(%{"trace" => %{"trace_id" => id}}) when is_binary(id) and byte_size(id) == 32 do
    id = String.downcase(id)
    if id =~ ~r/\A[0-9a-f]{32}\z/ and id != String.duplicate("0", 32), do: id, else: ""
  end

  defp trace_id(_contexts), do: ""

  defp user_id(_env_id, nil, nil), do: <<0::128>>

  defp user_id(env_id, anon, app) do
    {kind, id} = if app, do: {:app_user, app}, else: {:anonymous, anon}
    {:ok, {_, bin}} = env_id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  defp uuid_bin(nil), do: nil

  defp uuid_bin(s) do
    case Normalize.event_id(s) do
      nil -> nil
      dashed -> dashed |> String.replace("-", "") |> Base.decode16!(case: :lower)
    end
  end

  defp dt(ms), do: DateTime.from_unix!(ms, :millisecond)

  # -- client reports (06 §2.2.1: metrics only)

  defp client_report(%{payload: payload}) do
    with {:ok, %{"discarded_events" => list}} when is_list(list) <- Jason.decode(payload) do
      for %{"quantity" => n} = d <- Enum.take(list, 100), is_integer(n) and n > 0 do
        :telemetry.execute([:ket, :crashes, :client_report], %{quantity: n}, %{
          reason: label(d["reason"]),
          category: label(d["category"])
        })
      end
    end

    :ok
  end

  defp label(s) when is_binary(s), do: Normalize.cut(s, 64)
  defp label(_), do: "unknown"
end
