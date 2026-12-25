defmodule Ket.Ingest do
  @moduledoc """
  The ingest pipeline behind `KetWeb.Edge.Router` (01 §2.3, 02 §6.1): key auth, rate limit, batch-id dedup, decode
  (KPK or JSON) into one normalized event form, per-event limits, `Ket.Ingest.WAL.append/2`, then the post-ack fan-out.

  The normalized event is the tuple `Ket.Wire.decode/1` yields (see `Ket.Ingest.JSON`); both formats produce
  identical tuples for the same logical event. Per-event limit violations are rejections or warnings in the
  response (02 §2.2); only a bad frame, auth, rate or an unavailable WAL fail the request.

  Timestamps (02 §6.5 steps 2-3): a client clock off by at least `KET_INGEST_SKEW_THRESHOLD_MS` from the batch's
  `sent_at` is shifted by that offset (not on `/import` or with `"trust_timestamps": true` from a server key); then
  `ts > received_at + 1 h` becomes `received_at` with `properties.$ts_adjusted = true` (warning `future_timestamp`)
  and a `ts` older than the env's `retention_days` is dropped (warning `too_old`); one older than 7 days but within
  retention is kept with the warning `old_timestamp` (not on `/import`, which is for history). A skewed batch's
  offset is memoized per `batch_id` (`Ket.Ingest.Skew`), so its retries get the same `ts`.

  Keys (02 §6.2, §6.3, env setting `key_settings`, `Ket.Ingest.EnvConfig`): a publishable key with
  `allowed_origins` refuses a request whose `Origin` header is not in it (403 `forbidden`; a request without
  `Origin`, i.e. not from a browser, passes), and a key's own `rate`/`burst` replaces its kind's limit. PostHog
  bodies carry their key: it is found by a scan for a Ket key in the inflated body and authenticated before the
  JSON is parsed (the body's `api_key` must then be that key), so unauthenticated bodies never reach the decoder.

  Identity (01 §4.7): every accepted event gets a 14th element, `identity_verified` (boolean): true for `sk` keys,
  and for pk when its `app_user_id` is the `sub` of a valid Ket user token of this batch (the `ket-user-token`
  header, the JSON `user_token` field, or a KPK `0x81 IDENTITY` entry for that user). An invalid token never fails
  the request: its events are kept as unverified (see `Ket.Ingest.FanOut` for what consumers may do with them).

  After identity marking, `Ket.Compliance.Consent.enforce/3` drops or anonymizes events per the env consent mode and the
  client's region (`Ket.Ingest.Region`), and `Ket.Compliance.Suppression.filter/2` drops the events of erased or
  objecting data subjects (06 §5.6.5, warning `dsr_suppressed`); its drops are response warnings. Then enrichment (02 §6.5) in one step:
  `Ket.Groups.enrich/2` sets the `group_N` columns (an app DB failure keeps the event without them) and
  `Ket.Ingest.Enrich` adds the rest, giving the WAL form `{event, columns}`; hooks get the enriched events. `Ket.Ingest.Batcher` reads the WAL and encodes rows per ClickHouse table with
  `Ket.Ingest.Rows`.

  Send permissions (owner feedback 2026-12-05, `Ket.Ingest.EventRules`): right after decoding, each event is checked
  against the project's rules for its sender (`client` for a publishable key, `server` for a secret key, `imports`
  on `/i/v1/import` and historical captures, or the `sender` an internal caller names: `scripts`, `dashboard`). A
  denied event is rejected (`event_forbidden`, `event_schema_violation`, `event_rate_limited`, with the event name
  and a `message`) and counted in `ingest_warnings` under its name; when no event of the batch is accepted and one
  was denied, the request fails with 403 `forbidden` (`details.rejected`) and nothing is appended.
  """
  use Boundary,
    deps: [
      Ket.Keys,
      Ket.Proxy,
      Ket.Wire,
      Ket.Error,
      Ket.ID,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Analytics,
      Ket.Users,
      Ket.Tenancy,
      Ket.Egress,
      Ket.Groups,
      Ket.Events,
      Ket.Repo,
      Ket.Trace,
      Ket.Types.JSON
    ],
    exports: [
      EventRules,
      WAL,
      WAL.Group,
      WAL.Log,
      FanOut,
      RateLimit,
      Dedup,
      Tables,
      JSON,
      Portable,
      Compat,
      Inflight,
      Region,
      Rows,
      Enrich,
      EnvConfig,
      Batcher,
      Geo,
      UA,
      Bots,
      Tail,
      Warnings,
      Decompress
    ]

  alias Ket.Compliance.{Consent, Suppression}
  alias Ket.Error

  alias Ket.Ingest.{
    Batcher,
    Compat,
    Decompress,
    Dedup,
    Enrich,
    EnvConfig,
    EventRules,
    FanOut,
    JSON,
    RateLimit,
    Skew,
    WAL,
    Warnings
  }

  alias Ket.Events.Jobs.Discover
  alias Ket.Ingest.Jobs.RefreshGeoIP

  @max_batch 1000
  @max_name 200
  # 02 §2.2 and §6.2: compressed (what is read off the socket) and uncompressed request body
  @max_body 1_048_576
  @max_inflated 4 * 1024 * 1024
  @retry_after_wal 5
  # 02 §6.3: the WAL disk gate is the only load shed that answers 503 besides the in-flight bound
  @retry_after_pressure 30
  # 02 §6.5 step 3: a future ts becomes the receive time, one older than the env's retention is dropped
  @max_future_ms 3_600_000
  @day_ms 86_400_000
  # 02 §2.2: an event older than this (within retention) is kept with a warning
  @old_ms 7 * 86_400_000
  @skew_threshold_ms 60_000
  # posthog bodies: the Ket keys a body may name (`Ket.Keys` format), at most 3 tried
  @key_scan ~r/ket_(?:pk|sk)_[0-9A-Za-z]{20,64}/

  @typedoc "Normalized logical event (02 §2.1, see `Ket.Ingest.JSON`) plus `identity_verified` as element 14."
  @type event :: tuple()

  @typedoc """
  `endpoint`: `:batch | :event | :import | :posthog | {:segment, type}`. `token` is the key from the
  `Authorization`/`?k=` request (`nil` for PostHog bodies, which carry `api_key`). `user_token` is the optional
  `ket-user-token` header. `auth`, when present, is `early_auth/2` of `token` already done by the caller. Optional consent facts: `region` (`Ket.Ingest.Region`), `geo` (the CDN geo fields of `Ket.Proxy`, enrichment), `user_agent`, `gpc` (`Sec-GPC: 1`). `sent_at`: a send time (unix ms) from outside the body, posthog-js's `?_=`.
  """
  @type request :: %{
          required(:endpoint) => atom() | {:segment, String.t()},
          required(:token) => String.t() | nil,
          required(:ip) => String.t(),
          required(:content_type) => String.t() | nil,
          required(:encoding) => String.t() | nil,
          required(:body) => binary(),
          optional(:auth) => map() | nil,
          optional(:user_token) => String.t() | nil,
          optional(:region) => String.t() | nil,
          optional(:geo) => map() | nil,
          optional(:user_agent) => String.t() | nil,
          optional(:gpc) => boolean(),
          optional(:origin) => String.t() | nil,
          optional(:sent_at) => integer() | nil
        }

  @doc "Oban contribution (`Ket.Jobs`): the GeoIP database refresh and event discovery (02 §13)."
  def jobs, do: [crontab: [RefreshGeoIP.cron(), Discover.cron()]]

  @doc """
  Ingest health for readiness: `:ok`, or `{:stuck, tables}` when a batcher has had work for more than `stuck_ms`
  (default 120 s) without completing a ClickHouse insert (`Ket.Ingest.Batcher.health/1`).
  """
  @spec batcher_health(pos_integer()) :: :ok | {:stuck, [atom()]}
  def batcher_health(stuck_ms \\ 120_000), do: Batcher.health(stuck_ms)

  @doc "Milliseconds the oldest pending analytics batch of this node has waited (0 when none; alert metric `ingest.flush_lag`)."
  @spec flush_lag_ms() :: non_neg_integer()
  def flush_lag_ms, do: Batcher.lag_ms()

  @doc "The compressed request body limit (bytes) the router reads."
  def max_body, do: @max_body

  @doc """
  Runs a request. `{:ok, response, after_ack}`: the 200 body (02 §5.3) and a function the caller runs once the
  response is sent. `{:error, %Ket.Error{}}`: `details.retry_after` carries seconds for 429/503.
  """
  @spec ingest(request()) :: {:ok, map(), (-> :ok)} | {:error, Error.t()}
  def ingest(req) do
    received_at = System.os_time(:millisecond)

    # 13 §15.2: `ingest.auth`, `ingest.decode` (the batch header; the events are decoded lazily in `run/4`)
    with {:ok, early} <- Ket.Trace.span("ingest.auth", fn -> early_auth(req) end),
         {:ok, p} <-
           Ket.Trace.span("ingest.decode", fn ->
             req |> parse(early) |> Warnings.malformed(early && early.env_id)
           end),
         {:ok, auth} <- Ket.Trace.span("ingest.auth", fn -> late_auth(early, p, req) end),
         {:ok, cfg} <- EnvConfig.fetch(auth.env_id),
         :ok <- origin(auth, cfg, req),
         :ok <- rate(key_rate(auth, cfg), req, p.count) do
      process(auth, p, req, received_at)
    end
  end

  # 02 §6.2: a publishable key's browser origins; no `Origin` (a server, a beacon from a same-origin page) passes
  defp origin(%{kind: :pk, key_id: key_id}, cfg, req) do
    case {get_in(cfg.keys, [key_id, :allowed_origins]), req[:origin]} do
      {nil, _} -> :ok
      {_, nil} -> :ok
      {allowed, origin} -> if origin_allowed?(allowed, origin), do: :ok, else: forbidden_origin()
    end
  end

  defp origin(_auth, _cfg, _req), do: :ok

  defp forbidden_origin,
    do: {:error, Error.new(:forbidden, "this origin is not allowed for this key")}

  @doc """
  True when `origin` (`scheme://host[:port]`) matches an entry of `allowed`: exactly, or `scheme://*.domain`
  for any subdomain of `domain` (not `domain` itself), or `*` for any.
  """
  @spec origin_allowed?([String.t()], String.t()) :: boolean()
  def origin_allowed?(allowed, origin) do
    origin = String.downcase(origin)

    Enum.any?(allowed, fn entry ->
      entry = entry |> String.downcase() |> String.trim_trailing("/")

      case String.split(entry, "://*.", parts: 2) do
        ["*"] -> true
        [scheme, domain] -> wildcard?(origin, scheme, domain)
        [_] -> entry == origin
      end
    end)
  end

  defp wildcard?(origin, scheme, domain) do
    case String.split(origin, "://", parts: 2) do
      [^scheme, host] -> String.ends_with?(host, "." <> domain)
      _ -> false
    end
  end

  defp key_rate(auth, cfg) do
    case get_in(cfg.keys, [auth[:key_id], :rate]) do
      nil -> auth
      rate -> Map.put(auth, :rate, rate)
    end
  end

  defp process(auth, p, req, received_at) do
    cond do
      Dedup.seen?(auth.env_id, p.batch_id) ->
        {:ok, %{accepted: 0, duplicate: true}, fn -> :ok end}

      WAL.pressure() == :high ->
        {:error,
         Error.new(:unavailable, "ingest is shedding load", %{retry_after: @retry_after_pressure})}

      true ->
        run(auth, p, req, received_at)
    end
  end

  defp run(auth, p, req, received_at) do
    offset = skew(auth, p, req, received_at)

    with {:ok, cfg} <- EnvConfig.fetch(auth.env_id),
         {:ok, d} <-
           Ket.Trace.span("ingest.decode", %{"ket.stage" => "events"}, fn ->
             p.decode.() |> Warnings.malformed(auth.env_id)
           end),
         {events, rejected, warnings, per_event, old} =
           check(
             permit(d.slots, cfg, auth, req),
             d.warnings,
             {received_at, offset, cfg.retention_days, req.endpoint == :import}
           ),
         :ok <- all_denied(auth.env_id, events, rejected),
         events = mark(events, auth, [Map.get(req, :user_token), p[:user_token]], d[:identity]),
         {events, dropped} =
           Ket.Trace.span("ingest.consent", fn -> consent(auth, req, events) end),
         # too-old events sample only what consent keeps (its counts are already `too_old`)
         {old, _} = consent(auth, req, old),
         old = Enum.map(old, &Enrich.redact(&1, cfg)),
         {grouped, group_ws} = Ket.Groups.enrich(auth.env_id, events),
         {rows, enriched} =
           Ket.Trace.aggregate_time("ingest.enrich", length(grouped), fn ->
             enrich(grouped, cfg, auth, req, {received_at, offset})
           end),
         {rows, refused} = keep(rows, auth[:keep]),
         rows = source(rows, req[:source]),
         :ok <- traced_append(auth.env_id, rows) do
      Dedup.put(auth.env_id, p.batch_id)
      {counts, per_event, gone} = enrich_warnings(enriched, per_event)
      sum = fn _, a, b -> a + b end

      warnings =
        Enum.reduce([dropped, group_ws, counts, refused], warnings, &Map.merge(&2, &1, sum))

      # dropped events (too old, bots, blocked names) still name their event in `ingest_warnings`
      Warnings.batch(auth.env_id, rows ++ old ++ gone, rejected, warnings, per_event)
      respond(ctx(auth, p, req, received_at), rows, rejected, warnings, cfg.config_version)
    end
  end

  # -- send permissions (`Ket.Ingest.EventRules`): denied slots become rejections carrying the event and the reason

  @denials [:event_forbidden, :event_schema_violation, :event_rate_limited]

  defp permit(slots, cfg, auth, req) do
    if EventRules.empty?(cfg.event_rules) do
      slots
    else
      who = sender(auth, req)
      Enum.map(slots, &permit_slot(&1, cfg.event_rules, auth.env_id, who))
    end
  end

  defp permit_slot({:ok, ev} = slot, rules, env_id, who) do
    case EventRules.check(rules, env_id, who, ev) do
      :ok -> slot
      {:deny, d} -> {:denied, Map.put(d, :event, elem(ev, 0))}
    end
  end

  defp permit_slot(slot, _rules, _env_id, _who), do: slot

  @doc """
  The sender of a request for the send permissions: the internal caller's `sender`, else `imports` on the import
  endpoint, `client` for a publishable key, `server` for a secret key; `ids` the key id.
  """
  @spec sender(map(), map()) :: EventRules.sender()
  def sender(_auth, %{sender: %{type: _, ids: _} = s}), do: s

  def sender(auth, req) do
    type =
      cond do
        req[:endpoint] == :import -> "imports"
        auth[:kind] == :pk -> "client"
        true -> "server"
      end

    %{type: type, ids: if(is_binary(auth[:key_id]), do: [auth.key_id], else: [])}
  end

  # nothing accepted and something denied: the request is refused (403), its denials still counted
  defp all_denied(env_id, [], rejected) do
    case Enum.filter(rejected, &(&1.code in @denials)) do
      [] ->
        :ok

      [first | _] = denied ->
        Warnings.batch(env_id, [], rejected, %{}, %{})

        {:error,
         Error.new(:forbidden, first.message, %{
           rejected: Enum.take(denied, 20)
         })}
    end
  end

  defp all_denied(_env_id, _events, _rejected), do: :ok

  # 02 §6.5 step 2: import and `trust_timestamps` (server keys only) keep the client clock
  defp skew(auth, p, req, received_at) do
    trusted? = req.endpoint == :import or (auth.kind == :sk and p[:trust_timestamps] == true)
    threshold = Application.get_env(:ket, :ingest, [])[:skew_threshold_ms] || @skew_threshold_ms

    if trusted?,
      do: 0,
      else:
        Skew.stable(auth.env_id, p.batch_id, Enrich.offset(received_at, p[:sent_at], threshold))
  end

  # enrichment warnings are per event: `{code, event}`, the event as sampled (a dropped one too)
  defp enrich_warnings(enriched, per_event) do
    Enum.reduce(enriched, {%{}, per_event, []}, fn {code, ev}, {counts, per, gone} ->
      counts = Map.update(counts, code, 1, &(&1 + 1))
      per = Map.update(per, elem(ev, 7), [code], &[code | &1])
      {counts, per, if(code in [:bot_dropped, :blocked_event], do: [ev | gone], else: gone)}
    end)
  end

  defp enrich(events, cfg, auth, req, {received_at, offset}) do
    Enrich.run(events, cfg, %{
      env_id: auth.env_id,
      key_kind: auth.kind,
      key_id: auth[:key_id],
      ip: req[:ip],
      user_agent: req[:user_agent],
      region: req[:region],
      geo: req[:geo],
      source: req[:source],
      received_at: received_at,
      ts_offset_ms: offset
    })
  end

  # a peer's push filter (`Ket.Peering.Push`) sees the enriched rows
  defp keep(rows, nil), do: {rows, %{}}

  defp keep(rows, fun) do
    kept = Enum.filter(rows, fun)

    case length(rows) - length(kept) do
      0 -> {kept, %{}}
      n -> {kept, %{push_filter: n}}
    end
  end

  # `events.source` of an import (12 §9.3); SDK traffic keeps the column default `sdk`
  defp source(rows, nil), do: rows

  defp source(rows, src),
    do: Enum.map(rows, fn {ev, cols} -> {ev, Map.put(cols, :event_source, src)} end)

  # sync hooks run after the WAL ack and before the 200; the rest of the fan-out after the response. `rows` are the
  # WAL form `{event, columns}`: hooks and identity get the events, the tail the rows (promoted columns included)
  defp respond(ctx, rows, rejected, warnings, cfg_version) do
    events = Enum.map(rows, &elem(&1, 0))

    hooks =
      if events != [] and not ctx.import?,
        do: Ket.Trace.span("ingest.hooks", fn -> FanOut.sync(ctx, rows) end)

    response =
      %{accepted: length(events), rejected: rejected, duplicate: false, cfg_version: cfg_version}
      |> put_unless_empty(:warnings, warnings)
      |> put_unless_empty(:hooks, hooks)

    {:ok, response, fn -> after_ack(ctx, rows) end}
  end

  defp after_ack(_ctx, []), do: :ok
  defp after_ack(ctx, rows), do: FanOut.after_ack(ctx, rows)

  defp ctx(auth, p, req, received_at) do
    %{
      env_id: auth.env_id,
      key_id: auth.key_id,
      key_kind: auth.kind,
      batch_id: p.batch_id,
      received_at: received_at,
      import?: req.endpoint == :import
    }
  end

  # -- identity_verified (01 §4.7): each distinct token is verified once per batch

  defp mark(events, %{kind: :sk}, _tokens, _identity), do: Enum.map(events, &verified(&1, true))

  defp mark(events, auth, tokens, identity) do
    claims = for(t <- tokens, is_binary(t), do: {nil, t}) ++ (identity || [])
    ids = claims |> Enum.uniq() |> Enum.flat_map(&prove(auth.env_id, &1)) |> MapSet.new()
    Enum.map(events, &verified(&1, MapSet.member?(ids, elem(&1, 3))))
  end

  # an IDENTITY entry proves only the user it names
  defp prove(env_id, {app_user, token}) do
    case Ket.Keys.verify_user_token(env_id, token) do
      {:ok, sub} when app_user in [nil, sub] -> [sub]
      _ -> []
    end
  end

  defp verified(ev, v), do: Tuple.insert_at(ev, tuple_size(ev), v)

  defp consent(_auth, _req, []), do: {[], %{}}

  # consent (06 §5.3.3), then the DSR suppression check (06 §5.6.5): erased or objecting subjects' events go
  defp consent(auth, req, events) do
    {events, warnings} =
      Consent.enforce(events, Consent.config(auth.env_id), %{
        env_id: auth.env_id,
        key_kind: auth.kind,
        region: req[:region],
        gpc: req[:gpc] == true,
        ip: req.ip,
        user_agent: req[:user_agent]
      })

    case Suppression.filter(events, auth.env_id) do
      {events, 0} -> {events, warnings}
      {events, n} -> {events, Map.update(warnings, :dsr_suppressed, n, &(&1 + n))}
    end
  end

  @doc """
  Appends events the server built itself (complete `t:event/0` tuples, `identity_verified` set; e.g. the
  `$flag_exposure`s of remote flag evaluation, 05 §7.1) for an authenticated `auth`: consent is enforced from the
  request facts (`ip`, `region`, `gpc`, `user_agent`, as in `t:request/0`), then the batch path's bounds (a `ts`
  more than 1 h ahead becomes now, one older than retention and an over-long name or id are dropped), then the
  WAL. No rate limit, batch dedup or fan-out: the caller's endpoint did its own admission.
  """
  @spec append_events(%{kind: :pk | :sk, env_id: String.t()}, [event()], map()) ::
          :ok | {:error, Error.t()}
  def append_events(auth, events, req) do
    {events, _dropped} = consent(auth, req, events)

    # enrichment gives them received_at, retention_days and the client (02 §6.5); its warnings are not reported
    with {:ok, cfg} <- EnvConfig.fetch(auth.env_id) do
      now = System.os_time(:millisecond)
      oldest = now - cfg.retention_days * @day_ms

      # the batch path's bounds: client `ts` and ids reach here from untrusted callers (`/f/v1/exposures`)
      events =
        for ev <- events,
            limit(ev) == :ok,
            {:ok, ev, _} <- [bound_ts(ev, now, oldest, oldest)],
            permitted?(cfg, auth, req, ev),
            do: ev

      {rows, _} = enrich(events, cfg, auth, req, {now, 0})
      append(auth.env_id, rows)
    end
  end

  # server-built events (exposures) a send permission denies are dropped and counted, never failing the caller
  defp permitted?(cfg, auth, req, ev) do
    case EventRules.check(cfg.event_rules, auth.env_id, sender(auth, req), ev) do
      :ok ->
        true

      {:deny, d} ->
        Warnings.record(auth.env_id, d.code, elem(ev, 0), 1, fn ->
          Jason.encode!(%{reason: d.reason})
        end)

        false
    end
  end

  @doc """
  Ingests a JSON batch (02 §5.2 shape, string keys: `events`, optional `batch_id`, `sent_at`, `context`) that a
  server-side caller built (Op `events.capture`, the script bridge's `events.trigger`, `users.set_properties`,
  importers; 02 §12.3, §15) for `env_id`, as a secret key would send it: no key auth, rate limit or consent region
  (server traffic), the same limits, enrichment, governance, warnings, WAL and fan-out. Options: `historical: true`
  gives `/i/v1/import` semantics (no skew correction, no hooks, any `ts` within retention without the 7-day
  warning); `trust_timestamps: true` keeps client clocks; `ip`, `user_agent` (the end user's, for geo and UA);
  `source: "import:<kind>"` stores that in `events.source` (analytics imports, 12 §9.3; default `sdk`).
  Returns the 02 §5.3 response body; the post-ack fan-out has already run.
  """
  @spec ingest_internal(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def ingest_internal(env_id, batch, opts \\ []) do
    # (`sender` for the send permissions: `%{type, ids}`; default `imports` when historical, else `server`)
    received_at = System.os_time(:millisecond)
    auth = %{kind: :sk, env_id: env_id, key_id: nil, org_id: nil}

    req = %{
      endpoint: if(opts[:historical], do: :import, else: :batch),
      sender: internal_sender(opts),
      source: opts[:source],
      token: nil,
      ip: opts[:ip],
      user_agent: opts[:user_agent],
      content_type: "application/json",
      encoding: nil,
      body: ""
    }

    batch = if opts[:trust_timestamps], do: Map.put(batch, "trust_timestamps", true), else: batch

    with {:ok, p} <- parse_json(nil, batch),
         {:ok, response, after_ack} <- process(auth, p, req, received_at) do
      after_ack.()
      {:ok, response}
    end
  end

  # historical captures are imports whoever sends them
  defp internal_sender(opts) do
    cond do
      opts[:historical] -> %{type: "imports", ids: (opts[:sender] || %{ids: []}).ids}
      opts[:sender] -> opts[:sender]
      true -> %{type: "server", ids: []}
    end
  end

  @doc """
  Appends events a server-side producer built as JSON event maps (the 02 §5.2 event fields: `event`, `ts`,
  `app_user_id` / `anonymous_id`, `uuid`, `properties`, `set`, `set_once`, `unset`) to environment `env_id`: the
  script bridge's `events.trigger` and `users.set_props` (03 §5.4; R-3: the path of server-key ingest). The edge's
  per-event limits and timestamp bounds apply (a failing event is in `rejected`), the events are verified (a server
  path, 01 §4.7), consent is enforced (no client region), group columns are added, then the WAL and the post-ack
  fan-out (identity processing, the live tail) run before it returns. Runs where the WAL is: an edge node.
  `opts`: `:key_id` (recorded as the producer, default `"server"`), `:ip`, `:sender` (the send permissions' sender,
  `%{type, ids}`, default `server`).
  """
  @spec append_server(String.t(), [map()], keyword()) ::
          {:ok, %{accepted: non_neg_integer(), rejected: [map()]}} | {:error, Error.t()}
  def append_server(env_id, events, opts \\ []) when is_list(events) do
    # the same path as every server-built batch: limits, enrichment, governance, warnings, WAL and fan-out
    with {:ok, body} <-
           ingest_internal(env_id, %{"events" => events}, ip: opts[:ip], sender: opts[:sender]) do
      {:ok, %{accepted: body[:accepted] || 0, rejected: body[:rejected] || []}}
    end
  end

  # 13 §15.2 `ingest.wal_append` (a producer span), linked to the batch (13 §15.5 `event_batch`): the explorer finds
  # the batch's events by the uuids stored here
  defp traced_append(env_id, rows) do
    span = Ket.Trace.start_span("ingest.wal_append", %{"ket.events" => length(rows)}, :producer)

    rid = span && Ket.Trace.request_id()

    if rid do
      Ket.Trace.link("event_batch", rid)
      Ket.Trace.set(%{"ket.event.uuids" => Enum.flat_map(Enum.take(rows, 64), &row_uuid/1)})
    end

    result = append(env_id, rows)
    Ket.Trace.end_span(span, if(result == :ok, do: [], else: [error: "wal unavailable"]))
    result
  end

  defp row_uuid({ev, _cols}) when is_tuple(ev) and tuple_size(ev) > 7 do
    case Ecto.UUID.load(elem(ev, 7)) do
      {:ok, u} -> [u]
      _ -> []
    end
  end

  defp row_uuid(_), do: []

  defp append(_env_id, []), do: :ok

  defp append(env_id, events) do
    case WAL.append(env_id, events) do
      :ok ->
        :ok

      {:error, _} ->
        {:error,
         Error.new(:unavailable, "ingest is unavailable", %{retry_after: @retry_after_wal})}
    end
  end

  defp put_unless_empty(map, _key, v) when v in [nil, %{}, []], do: map
  defp put_unless_empty(map, key, v), do: Map.put(map, key, v)

  # -- auth: a key from the header or `?k=` is checked before anything is parsed

  # the router authenticates the header/`?k=` key before reading the body and passes the result as `auth`
  defp early_auth(%{auth: auth}), do: {:ok, auth}
  defp early_auth(req), do: early_auth(req.token, req.endpoint, req[:ip])

  @doc """
  Checks the `Authorization`/`?k=` key of a request before its body is read: `{:ok, nil}` when there is none (the
  key is then in the body), `{:ok, auth}` to pass as the request's `auth`, or the 401/403 error. `ip` (the client
  address) is checked against an `sk` key's R-19 allowlist. A caller may build the `auth` itself; `rate` and `keep`
  (a function of a WAL row `{event, columns}` that says whether it is stored) are then its own limits.
  """
  @spec early_auth(String.t() | nil, atom() | {:segment, String.t()}, String.t() | nil) ::
          {:ok, map() | nil} | {:error, Error.t()}
  def early_auth(token, endpoint, ip \\ nil)
  def early_auth(nil, _endpoint, _ip), do: {:ok, nil}
  def early_auth(token, endpoint, ip), do: authenticate(token, endpoint, ip)

  defp late_auth(nil, p, req), do: authenticate(p.token, req.endpoint, req[:ip])
  defp late_auth(auth, _p, _req), do: {:ok, auth}

  defp authenticate(token, endpoint, ip) do
    case Ket.Keys.authenticate_public(token, ip) do
      {:ok, %{kind: :pk}} when endpoint == :import ->
        {:error, Error.new(:forbidden, "this endpoint needs a secret key")}

      {:ok, auth} ->
        {:ok, auth}

      :error ->
        {:error, Error.new(:unauthenticated, "missing or invalid key")}
    end
  end

  defp rate(auth, req, count) do
    case RateLimit.check(auth, req.ip, count, req.endpoint == :import) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "rate limit exceeded", %{retry_after: secs})}
    end
  end

  # -- parse: header (KPK) or JSON body; returns the count for the rate limit and a lazy decode

  defp parse(%{endpoint: e, content_type: "application/vnd.ket.kpk" <> _, body: body}, _early)
       when e in [:batch, :import],
       do: parse_kpk(body)

  defp parse(req, early) do
    with {:ok, data} <- Decompress.run(req.encoding, req.body, @max_inflated) |> wire_error(),
         {:ok, scanned} <- scan_key(req.endpoint, early, data, req[:ip]),
         {:ok, json} <- json(data),
         {:ok, token, batch} <- shape(req.endpoint, json, req[:sent_at]),
         :ok <- same_key(scanned, token) do
      parse_json(token, batch)
    end
  end

  # a body that carries its key (PostHog, Segment's `writeKey`): authenticated before the JSON decoder runs
  defp scan_key(endpoint, nil, data, ip) when endpoint == :posthog or is_tuple(endpoint) do
    found =
      @key_scan
      |> Regex.scan(data)
      |> Enum.map(&hd/1)
      |> Enum.uniq()
      |> Enum.take(3)
      |> Enum.find(&match?({:ok, _}, authenticate(&1, endpoint, ip)))

    if found,
      do: {:ok, found},
      else: {:error, Error.new(:unauthenticated, "missing or invalid key")}
  end

  defp scan_key(_endpoint, _early, _data, _ip), do: {:ok, nil}

  # the authenticated key must be the one the body names, not merely appear in it
  defp same_key(nil, _token), do: :ok
  defp same_key(key, key), do: :ok
  defp same_key(_key, _token), do: {:error, Error.new(:unauthenticated, "missing or invalid key")}

  defp parse_kpk(body) do
    case Ket.Wire.header(body) do
      {:ok, h} ->
        {:ok,
         %{
           token: nil,
           count: h.event_count,
           batch_id: h.batch_id,
           sent_at: h.sent_at,
           decode: fn -> decode_kpk(body) end
         }}

      {:error, code} ->
        {:error, wire_error(code)}
    end
  end

  defp decode_kpk(body) do
    case Ket.Wire.decode(body) do
      {:ok, b} ->
        {:ok,
         %{slots: Enum.map(b.events, &{:ok, &1}), warnings: b.warnings, identity: b.identity}}

      {:error, code} ->
        {:error, wire_error(code)}
    end
  end

  # JSON nesting costs heap, not input: a 4 MiB body of `[` must not grow the request process without bound
  defp json(data) do
    parent = self()
    ref = make_ref()

    {pid, mon} =
      :erlang.spawn_opt(
        fn -> send(parent, {ref, decode_json(data)}) end,
        [:monitor, {:max_heap_size, %{size: 8_000_000, kill: true, error_logger: false}}]
      )

    receive do
      {^ref, {:ok, v}} ->
        Process.demonitor(mon, [:flush])
        {:ok, v}

      {^ref, :error} ->
        Process.demonitor(mon, [:flush])
        {:error, Error.new(:invalid_frame, "the body is not valid JSON")}

      # the heap limit: deep nesting or a body of very many small values; 413 makes the SDK split the batch
      {:DOWN, ^mon, _, ^pid, _} ->
        {:error, Error.new(:payload_too_large, "the body is too large or nested too deeply")}
    end
  end

  defp decode_json(data) do
    {:ok, :json.decode(data)}
  catch
    _, _ -> :error
  end

  # -> {:ok, token_from_body, batch_map}; `query_sent_at` is posthog-js's `?_=<ms>` send time
  defp shape(:batch, %{} = b, _), do: {:ok, nil, b}
  defp shape(:import, %{} = b, _), do: {:ok, nil, b}

  defp shape(:event, %{} = e, _),
    do: {:ok, nil, %{"events" => [e], "user_token" => JSON.get(e, "user_token")}}

  # the compat send time feeds the clock-skew step like a Ket batch's `sent_at`
  defp shape(:posthog, body, query_sent_at) do
    case Compat.posthog(body) do
      {:ok, token, events} ->
        {:ok, token, %{"events" => events, "sent_at" => field(body, "sent_at") || query_sent_at}}

      :error ->
        bad_shape()
    end
  end

  defp shape({:segment, type}, body, _) do
    case Compat.segment(type, body) do
      {:ok, token, events} ->
        {:ok, token, %{"events" => events, "sent_at" => field(body, "sentAt")}}

      :error ->
        bad_shape()
    end
  end

  defp shape(_, _, _), do: bad_shape()

  defp field(%{} = body, key), do: JSON.get(body, key)
  defp field(_body, _key), do: nil

  defp bad_shape,
    do: {:error, Error.new(:invalid_frame, "the body is not a valid event or batch")}

  defp parse_json(token, %{"events" => events} = b) when is_list(events) do
    raw_id = JSON.get(b, "batch_id")
    batch_id = raw_id |> JSON.uuid() |> ok_or_nil()
    # a malformed batch_id only loses dedup (02 §5.2): say so instead of failing the batch
    id_warnings = if raw_id != nil and batch_id == nil, do: [:invalid_batch_id], else: []

    cond do
      events == [] ->
        {:error, Error.new(:invalid_frame, "a batch needs at least one event")}

      length(events) > @max_batch ->
        {:error, Error.new(:batch_too_large, "a batch holds at most #{@max_batch} events")}

      true ->
        context =
          case JSON.get(b, "context") do
            %{} = c -> c
            _ -> %{}
          end

        sent_at = b |> JSON.get("sent_at") |> JSON.time() |> ok_or_nil()

        {:ok,
         %{
           token: token,
           count: length(events),
           batch_id: batch_id,
           user_token: JSON.get(b, "user_token"),
           sent_at: sent_at,
           trust_timestamps: JSON.get(b, "trust_timestamps") == true,
           decode: fn ->
             # an event without ts is sent_at on the client clock, which the skew step then corrects
             {slots, ws} = JSON.events(events, batch_id, context, sent_at)
             {:ok, %{slots: slots, warnings: id_warnings ++ ws}}
           end
         }}
    end
  end

  defp parse_json(_, _), do: bad_shape()

  defp ok_or_nil({:ok, v}), do: v
  defp ok_or_nil(:error), do: nil

  # -- per-event limits common to both formats; the index is the event's position in the decoded batch

  defp check(slots, warnings, {received_at, offset, retention_days, import?}) do
    oldest = received_at - retention_days * @day_ms
    # history is expected on /import: no warning for old events there
    stale = if import?, do: oldest, else: received_at - @old_ms

    {events, rejected, warnings, old} =
      slots
      |> Enum.with_index()
      |> Enum.reduce(
        {[], [], warnings, []},
        &check_slot(&1, &2, {received_at, oldest, offset, stale})
      )

    # the edge's per-event warnings are `{code, uuid}` (02 §13: aggregated per event name)
    per_event =
      for {code, <<_::128>> = uuid} <- warnings, reduce: %{} do
        acc -> Map.update(acc, uuid, [code], &[code | &1])
      end

    {Enum.reverse(events), Enum.reverse(rejected), count_warnings(warnings), per_event,
     Enum.map(old, &(&1 |> Enrich.scrub() |> verified(false)))}
  end

  defp check_slot({:skip, _}, acc, _), do: acc

  defp check_slot({{:denied, d}, i}, {ok, bad, ws, old}, _),
    do: {ok, [%{index: i, code: d.code, event: d.event, message: d.reason} | bad], ws, old}

  defp check_slot({{:error, code}, i}, {ok, bad, ws, old}, _),
    do: {ok, [%{index: i, code: code} | bad], ws, old}

  defp check_slot({{:ok, ev}, i}, {ok, bad, ws, old}, {now, oldest, offset, stale}) do
    case limit(ev) do
      :ok ->
        case ev |> put_elem(1, elem(ev, 1) + offset) |> bound_ts(now, oldest, stale) do
          {:ok, ev, w} -> {[ev | ok], bad, w ++ ws, old}
          {:drop, ev, w} -> {ok, bad, w ++ ws, [ev | old]}
        end

      {:error, code} ->
        {ok, [%{index: i, code: code} | bad], ws, old}
    end
  end

  defp bound_ts(ev, now, oldest, stale) do
    ts = elem(ev, 1)

    cond do
      ts > now + @max_future_ms ->
        {:ok, ev |> put_elem(1, now) |> put_elem(8, ts_adjusted(elem(ev, 8))),
         [{:future_timestamp, elem(ev, 7)}]}

      ts < oldest ->
        {:drop, ev, [{:too_old, elem(ev, 7)}]}

      ts < stale ->
        {:ok, ev, [{:old_timestamp, elem(ev, 7)}]}

      true ->
        {:ok, ev, []}
    end
  end

  # first write wins in the JSON column, so a client's own `$ts_adjusted` cannot mask ours
  defp ts_adjusted("{}"), do: ~s({"$ts_adjusted":true})
  defp ts_adjusted("{" <> rest), do: ~s({"$ts_adjusted":true,) <> rest
  defp ts_adjusted(props), do: props

  defp limit(ev) do
    cond do
      byte_size(elem(ev, 0)) > @max_name -> {:error, :name_too_long}
      Enum.any?([elem(ev, 2), elem(ev, 3)], &too_long?/1) -> {:error, :distinct_id_too_long}
      true -> :ok
    end
  end

  defp too_long?(id), do: is_binary(id) and byte_size(id) > @max_name

  # the KPK decoder reports `[code: n]`, the JSON path a flat code list
  defp count_warnings(ws) do
    Enum.reduce(ws, %{}, fn
      {code, n}, acc when is_integer(n) -> Map.update(acc, code, n, &(&1 + n))
      {code, _uuid}, acc -> Map.update(acc, code, 1, &(&1 + 1))
      code, acc -> Map.update(acc, code, 1, &(&1 + 1))
    end)
  end

  defp wire_error({:ok, _} = ok), do: ok
  defp wire_error({:error, code}), do: {:error, wire_error(code)}
  defp wire_error(:body_too_large), do: Error.new(:payload_too_large, "the body is too large")
  defp wire_error(code) when is_atom(code), do: Error.new(code, "invalid request: #{code}")

  @doc """
  The client address of a socket peer and its `X-Forwarded-For` value (`Ket.Proxy.resolve/2`: the rightmost entry
  that is not a trusted proxy, read only when the peer itself is trusted). The public listener resolves every
  request once in `KetWeb.Plugs.ClientIP` (all forwarding headers and presets); this is the XFF-only form.
  """
  @spec client_ip(:inet.ip_address(), String.t() | nil) :: String.t()
  def client_ip(remote_ip, forwarded_for) do
    headers = if forwarded_for in [nil, ""], do: [], else: [{"x-forwarded-for", forwarded_for}]
    Ket.Proxy.ntoa(Ket.Proxy.resolve(remote_ip, headers).client)
  end

  @doc "Whether the socket peer is a trusted proxy (`Ket.Proxy.trusted?/1`)."
  @spec trusted_peer?(:inet.ip_address()) :: boolean()
  def trusted_peer?(remote_ip), do: Ket.Proxy.trusted?(remote_ip)
end
