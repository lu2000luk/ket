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
  and a `ts` older than the env's `retention_days` is dropped (warning `too_old`).

  Identity (01 §4.7): every accepted event gets a 14th element, `identity_verified` (boolean): true for `sk` keys,
  and for pk when its `app_user_id` is the `sub` of a valid Ket user token of this batch (the `ket-user-token`
  header, the JSON `user_token` field, or a KPK `0x81 IDENTITY` entry for that user). An invalid token never fails
  the request: its events are kept as unverified (see `Ket.Ingest.FanOut` for what consumers may do with them).

  After identity marking, `Ket.Compliance.Consent.enforce/3` drops or anonymizes events per the env consent mode and the
  client's region (`Ket.Ingest.Region`); its drops are response warnings. Then enrichment (02 §6.5) in one step:
  `Ket.Groups.enrich/2` sets the `group_N` columns (an app DB failure keeps the event without them) and
  `Ket.Ingest.Enrich` adds the rest, giving the WAL form `{event, columns}`; hooks get the enriched events. `Ket.Ingest.Batcher` reads the WAL and encodes rows per ClickHouse table with
  `Ket.Ingest.Rows`.
  """
  use Boundary,
    deps: [
      Ket.Keys,
      Ket.Wire,
      Ket.Error,
      Ket.ID,
      Ket.Cluster,
      Ket.Compliance,
      Ket.CH,
      Ket.Users,
      Ket.Tenancy,
      Ket.Egress,
      Ket.Groups
    ],
    exports: [
      WAL,
      FanOut,
      RateLimit,
      Dedup,
      Tables,
      JSON,
      Compat,
      Inflight,
      Region,
      Rows,
      Batcher,
      Geo,
      UA,
      Bots,
      Tail,
      Warnings
    ]

  alias Ket.Compliance.Consent
  alias Ket.Error

  alias Ket.Ingest.{
    Compat,
    Decompress,
    Dedup,
    Enrich,
    EnvConfig,
    FanOut,
    JSON,
    RateLimit,
    WAL,
    Warnings
  }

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
  @skew_threshold_ms 60_000

  @typedoc "Normalized logical event (02 §2.1, see `Ket.Ingest.JSON`) plus `identity_verified` as element 14."
  @type event :: tuple()

  @typedoc """
  `endpoint`: `:batch | :event | :import | :posthog | {:segment, type}`. `token` is the key from the
  `Authorization`/`?k=` request (`nil` for PostHog bodies, which carry `api_key`). `user_token` is the optional
  `ket-user-token` header. `auth`, when present, is `early_auth/2` of `token` already done by the caller. Optional consent facts: `region` (`Ket.Ingest.Region`), `user_agent`, `gpc` (`Sec-GPC: 1`).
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
          optional(:user_agent) => String.t() | nil,
          optional(:gpc) => boolean()
        }

  @doc "Oban contribution (`Ket.Jobs`): the GeoIP database refresh."
  def jobs, do: [crontab: [RefreshGeoIP.cron()]]

  @doc "The compressed request body limit (bytes) the router reads."
  def max_body, do: @max_body

  @doc """
  Runs a request. `{:ok, response, after_ack}`: the 200 body (02 §5.3) and a function the caller runs once the
  response is sent. `{:error, %Ket.Error{}}`: `details.retry_after` carries seconds for 429/503.
  """
  @spec ingest(request()) :: {:ok, map(), (-> :ok)} | {:error, Error.t()}
  def ingest(req) do
    received_at = System.os_time(:millisecond)

    with {:ok, early} <- early_auth(req),
         {:ok, p} <- req |> parse() |> Warnings.malformed(early && early.env_id),
         {:ok, auth} <- late_auth(early, p, req),
         :ok <- rate(auth, req, p.count) do
      process(auth, p, req, received_at)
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
    cfg = EnvConfig.get(auth.env_id)
    offset = skew(auth, p, req, received_at)

    with {:ok, d} <- p.decode.() |> Warnings.malformed(auth.env_id),
         {events, rejected, warnings, per_event, old} =
           check(d.slots, d.warnings, {received_at, offset, cfg.retention_days}),
         events = mark(events, auth, [Map.get(req, :user_token), p[:user_token]], d[:identity]),
         {events, dropped} = consent(auth, req, events),
         {grouped, group_ws} = Ket.Groups.enrich(auth.env_id, events),
         {rows, enriched} = enrich(grouped, cfg, auth, req, {received_at, offset}),
         :ok <- append(auth.env_id, rows) do
      Dedup.put(auth.env_id, p.batch_id)
      {counts, per_event, gone} = enrich_warnings(enriched, per_event)
      sum = fn _, a, b -> a + b end
      warnings = Enum.reduce([dropped, group_ws, counts], warnings, &Map.merge(&2, &1, sum))
      # dropped events (too old, bots) still name their event in `ingest_warnings`
      Warnings.batch(auth.env_id, rows ++ old ++ gone, rejected, warnings, per_event)
      respond(ctx(auth, p, req, received_at), Enum.map(rows, &elem(&1, 0)), rejected, warnings)
    end
  end

  # 02 §6.5 step 2: import and `trust_timestamps` (server keys only) keep the client clock
  defp skew(auth, p, req, received_at) do
    trusted? = req.endpoint == :import or (auth.kind == :sk and p[:trust_timestamps] == true)
    threshold = Application.get_env(:ket, :ingest, [])[:skew_threshold_ms] || @skew_threshold_ms
    if trusted?, do: 0, else: Enrich.offset(received_at, p[:sent_at], threshold)
  end

  # enrichment warnings are per event: `{code, event}`, the event as sampled (a dropped one too)
  defp enrich_warnings(enriched, per_event) do
    Enum.reduce(enriched, {%{}, per_event, []}, fn {code, ev}, {counts, per, gone} ->
      counts = Map.update(counts, code, 1, &(&1 + 1))
      per = Map.update(per, elem(ev, 7), [code], &[code | &1])
      {counts, per, if(code == :bot_dropped, do: [ev | gone], else: gone)}
    end)
  end

  defp enrich(events, cfg, auth, req, {received_at, offset}) do
    Enrich.run(events, cfg, %{
      env_id: auth.env_id,
      key_kind: auth.kind,
      key_id: auth[:key_id],
      ip: req[:ip],
      user_agent: req[:user_agent],
      received_at: received_at,
      ts_offset_ms: offset
    })
  end

  # sync hooks run after the WAL ack and before the 200; the rest of the fan-out after the response
  defp respond(ctx, events, rejected, warnings) do
    hooks = if events != [], do: FanOut.sync(ctx, events)

    response =
      %{accepted: length(events), rejected: rejected, duplicate: false}
      |> put_unless_empty(:warnings, warnings)
      |> put_unless_empty(:hooks, hooks)

    {:ok, response, fn -> after_ack(ctx, events) end}
  end

  defp after_ack(_ctx, []), do: :ok
  defp after_ack(ctx, events), do: FanOut.after_ack(ctx, events)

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

  defp consent(auth, req, events) do
    Consent.enforce(events, Consent.config(auth.env_id), %{
      env_id: auth.env_id,
      key_kind: auth.kind,
      region: req[:region],
      gpc: req[:gpc] == true,
      ip: req.ip,
      user_agent: req[:user_agent]
    })
  end

  @doc """
  Appends events the server built itself (complete `t:event/0` tuples, `identity_verified` set; e.g. the
  `$flag_exposure`s of remote flag evaluation, 05 §7.1) for an authenticated `auth`: consent is enforced from the
  request facts (`ip`, `region`, `gpc`, `user_agent`, as in `t:request/0`), then the WAL. No rate limit, batch
  dedup or fan-out: the caller's endpoint did its own admission.
  """
  @spec append_events(%{kind: :pk | :sk, env_id: String.t()}, [event()], map()) ::
          :ok | {:error, Error.t()}
  def append_events(auth, events, req) do
    {events, _dropped} = consent(auth, req, events)

    # enrichment gives them received_at, retention_days and the client (02 §6.5); its warnings are not reported
    cfg = EnvConfig.get(auth.env_id)
    {rows, _} = enrich(events, cfg, auth, req, {System.os_time(:millisecond), 0})
    append(auth.env_id, rows)
  end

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
  defp early_auth(req), do: early_auth(req.token, req.endpoint)

  @doc """
  Checks the `Authorization`/`?k=` key of a request before its body is read: `{:ok, nil}` when there is none (the
  key is then in the body), `{:ok, auth}` to pass as the request's `auth`, or the 401/403 error.
  """
  @spec early_auth(String.t() | nil, atom() | {:segment, String.t()}) ::
          {:ok, map() | nil} | {:error, Error.t()}
  def early_auth(nil, _endpoint), do: {:ok, nil}
  def early_auth(token, endpoint), do: authenticate(token, endpoint)

  defp late_auth(nil, p, req), do: authenticate(p.token, req.endpoint)
  defp late_auth(auth, _p, _req), do: {:ok, auth}

  defp authenticate(token, endpoint) do
    case Ket.Keys.authenticate_public(token) do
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

  defp parse(%{endpoint: e, content_type: "application/vnd.ket.kpk" <> _, body: body})
       when e in [:batch, :import],
       do: parse_kpk(body)

  defp parse(req) do
    with {:ok, data} <- Decompress.run(req.encoding, req.body, @max_inflated) |> wire_error(),
         {:ok, json} <- json(data),
         {:ok, token, batch} <- shape(req.endpoint, json) do
      parse_json(token, batch)
    end
  end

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

  # -> {:ok, token_from_body, batch_map}
  defp shape(:batch, %{} = b), do: {:ok, nil, b}
  defp shape(:import, %{} = b), do: {:ok, nil, b}

  defp shape(:event, %{} = e),
    do: {:ok, nil, %{"events" => [e], "user_token" => JSON.get(e, "user_token")}}

  defp shape(:posthog, body) do
    case Compat.posthog(body) do
      {:ok, token, events} -> {:ok, token, %{"events" => events}}
      :error -> bad_shape()
    end
  end

  defp shape({:segment, type}, body) do
    case Compat.segment(type, body) do
      {:ok, token, events} -> {:ok, token, %{"events" => events}}
      :error -> bad_shape()
    end
  end

  defp shape(_, _), do: bad_shape()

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

  defp check(slots, warnings, {received_at, offset, retention_days}) do
    oldest = received_at - retention_days * @day_ms

    {events, rejected, warnings, old} =
      slots
      |> Enum.with_index()
      |> Enum.reduce({[], [], warnings, []}, &check_slot(&1, &2, {received_at, oldest, offset}))

    # the edge's per-event warnings are `{code, uuid}` (02 §13: aggregated per event name)
    per_event =
      for {code, <<_::128>> = uuid} <- warnings, reduce: %{} do
        acc -> Map.update(acc, uuid, [code], &[code | &1])
      end

    {Enum.reverse(events), Enum.reverse(rejected), count_warnings(warnings), per_event,
     Enum.map(old, &(&1 |> Enrich.scrub() |> verified(false)))}
  end

  defp check_slot({:skip, _}, acc, _), do: acc

  defp check_slot({{:error, code}, i}, {ok, bad, ws, old}, _),
    do: {ok, [%{index: i, code: code} | bad], ws, old}

  defp check_slot({{:ok, ev}, i}, {ok, bad, ws, old}, {now, oldest, offset}) do
    case limit(ev) do
      :ok ->
        case ev |> put_elem(1, elem(ev, 1) + offset) |> bound_ts(now, oldest) do
          {:ok, ev, w} -> {[ev | ok], bad, w ++ ws, old}
          {:drop, ev, w} -> {ok, bad, w ++ ws, [ev | old]}
        end

      {:error, code} ->
        {ok, [%{index: i, code: code} | bad], ws, old}
    end
  end

  defp bound_ts(ev, now, oldest) do
    ts = elem(ev, 1)

    cond do
      ts > now + @max_future_ms ->
        {:ok, ev |> put_elem(1, now) |> put_elem(8, ts_adjusted(elem(ev, 8))),
         [{:future_timestamp, elem(ev, 7)}]}

      ts < oldest ->
        {:drop, ev, [{:too_old, elem(ev, 7)}]}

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
  The client address: the socket peer, or, when the peer is a trusted proxy (IP or CIDR), the rightmost
  `X-Forwarded-For` entry that is not itself a trusted proxy (so CDN -> LB chains work). Entries left of it are
  client-supplied and never used. Behind an ingress set `KET_INGEST_TRUSTED_PROXIES`, or every client shares the
  ingress address's per-IP rate bucket.
  """
  @spec client_ip(:inet.ip_address(), String.t() | nil) :: String.t()
  def client_ip(remote_ip, forwarded_for) do
    peer = remote_ip |> :inet.ntoa() |> to_string()

    if forwarded_for not in [nil, ""] and trusted_peer?(remote_ip),
      do: forwarded_for |> String.split(",") |> Enum.map(&String.trim/1) |> untrusted(peer),
      else: peer
  end

  # walks right to left past trusted hops; all trusted: the leftmost is the best known
  defp untrusted(hops, peer) do
    hops
    |> Enum.reverse()
    |> Enum.reduce_while(peer, fn hop, _ ->
      if trusted_hop?(hop), do: {:cont, hop}, else: {:halt, hop}
    end)
  end

  defp trusted_hop?(hop) do
    case :inet.parse_address(to_charlist(hop)) do
      {:ok, ip} -> trusted_peer?(ip)
      _ -> false
    end
  end

  @doc "Whether the socket peer is in `config :ket, :ingest, trusted_proxies` (IPs or CIDRs)."
  @spec trusted_peer?(:inet.ip_address()) :: boolean()
  def trusted_peer?(remote_ip) do
    trusted = Application.get_env(:ket, :ingest, [])[:trusted_proxies] || []
    Enum.any?(trusted, &in_cidr?(remote_ip, &1))
  end

  defp in_cidr?(ip, cidr) do
    {addr, len} =
      case String.split(cidr, "/") do
        [a] -> {a, nil}
        [a, l] -> {a, Integer.parse(l)}
      end

    with {:ok, net} <- :inet.parse_address(to_charlist(addr)),
         true <- tuple_size(net) == tuple_size(ip) do
      bits = tuple_size(ip) * if(tuple_size(ip) == 4, do: 8, else: 16)

      len =
        case len do
          nil -> bits
          {n, ""} when n in 0..128 -> n
          _ -> -1
        end

      len in 0..bits//1 and prefix(ip, bits, len) == prefix(net, bits, len)
    else
      _ -> false
    end
  end

  defp prefix(ip, bits, len) do
    w = div(bits, tuple_size(ip))
    n = ip |> Tuple.to_list() |> Enum.reduce(0, &(Bitwise.bsl(&2, w) + &1))
    Bitwise.bsr(n, bits - len)
  end
end
