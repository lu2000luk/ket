defmodule Ket.Traces.Store do
  @moduledoc """
  The write side of request trace storage (13 §17, §20, #258). A kept trace (`Ket.Traces.finish/2`) becomes one
  `request_traces` summary row and one `otel_spans` row per span (`service_name = 'ket'`, `scope_name =
  'ket.request'`, the request's trace id, `retention_days = ttl_days`), appended to the node's WAL as one record
  (`{:request_trace, columns}` plus `{:otel_span, columns}` entries) that the `request_traces` and `otel_spans`
  batchers write, so traces get the WAL's durability, backpressure and analytics-outage buffering. Env-less requests
  are stored under the zero env id.

  Edge (27 §9.2, #566): the summary's `edge_*`, `replica_*` and `deployment_id` columns come from the trace's `edge`
  (`Ket.Trace.Edge.read/3`, set by `KetWeb.RequestId.finish/1`) and this node's Railway facts; span resources gain
  `ket.platform` and `cloud.region` on Railway.

  Privacy (13 §20.1), per the env's ingest config (`Ket.Ingest.EnvConfig`; env-less requests: the defaults): the
  client IP per `ip_mode` (`drop`: not stored, `truncate`: IPv4 /24, IPv6 /48, `full`), geo at `geo_precision`,
  and span attributes, events and status messages through the env's PII policy like event properties.

  Size (13 §20.2): a trace whose spans encode to more than 256 KiB loses the events of its deepest spans first,
  then their attributes (`ket.link.*` and `ket.aggregate.*` stay), then its deepest spans; the root then carries
  `ket.truncated = true` and `ket.dropped_spans`, and `[:ket, :trace, :truncated]` counts it.

  Backpressure (13 §20.3): `admit?/0` is false once the WAL is at half its byte budget (`Ket.Ingest.WAL.level/0`),
  so traces are dropped (`budget`) before ingest is affected; a refused append is dropped too. Both count in
  `[:ket, :trace, :write_dropped]` (`count`; `reason` `wal` or `append`), never retried.

  Links (13 §15.5): the summary's `links` are the spans' `ket.link.*` (at most 32 `kind:id`); a span linking a
  script invocation or an AI request also gets an OTel span link to that record's own exported span
  (`Ket.Otel.Export.span_ref/3`). Kept traces of an env with an `otlp` integration exporting `request_traces`
  go out through `Ket.Otel.Export.request_trace/3`.
  """

  alias Ket.Compliance.PII
  alias Ket.Ingest.{EnvConfig, WAL}
  alias Ket.Otel.Export
  alias Ket.Trace.Edge
  alias Ket.Traces.Vars

  @max_bytes 262_144
  @span_overhead 160
  @max_links 32
  @kinds %{internal: 1, server: 2, client: 3, producer: 4, consumer: 5}
  @keep_attrs ~w(ket.link.kind ket.link.id ket.link.parent ket.link.ids ket.link.more ket.aggregate.count
                 ket.aggregate.total_ns ket.aggregate.max_ns ket.cached ket.phase)

  @doc "Whether kept traces are written (`config :ket, Ket.Traces.Store, enabled: false` turns it off; tests)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(Application.get_env(:ket, __MODULE__, []), :enabled, true)

  @doc "The env id rows of env-less requests are stored under (the zero UUID)."
  @spec instance_env() :: String.t()
  def instance_env, do: Ket.ID.encode("env", <<0::128>>)

  @doc "False while the WAL is at half its byte budget or more: the trace is dropped before it is built."
  @spec admit?() :: boolean()
  def admit? do
    if WAL.level() == :ok do
      true
    else
      dropped(:wal)
      false
    end
  end

  @doc """
  Writes a kept trace (`Ket.Trace.finish/0` with complete `vars`, the `trace.decide` span added). `meta`:
  `reason` (the keep reason), `ttl_days`. Returns `:ok` or `{:error, :append}` (counted, not retried).
  """
  @spec write(map(), map()) :: :ok | {:error, :append}
  def write(trace, meta) do
    if enabled?(), do: append(trace, meta), else: :ok
  end

  defp append(trace, meta) do
    env_id = trace.env_id || instance_env()
    {summary, spans} = build(trace, meta, config(trace.env_id))
    rows = Enum.map(spans, &span_row(&1, summary, meta))

    case WAL.append(env_id, [{:request_trace, summary} | Enum.map(rows, &{:otel_span, &1})]) do
      :ok ->
        if trace.env_id,
          do:
            Export.request_trace(
              env_id,
              spans,
              summary.error_count > 0 or summary.status >= 500
            )

        :ok

      _ ->
        dropped(:append)
        {:error, :append}
    end
  end

  @doc """
  The summary row (atom keys, the `request_traces` columns but `env_id`; `ts` in unix ms) and the spans (absolute
  unix nanoseconds, scrubbed and fitted to 256 KiB) of a kept trace under the ingest config `cfg`.
  """
  @spec build(map(), map(), map()) :: {map(), [map()]}
  def build(trace, meta, cfg) do
    v = trace.vars
    links = Map.get(trace, :links) || links(trace.spans)
    {spans, truncated?} = trace |> spans(cfg.pii_policy) |> fit()
    if truncated?, do: :telemetry.execute([:ket, :trace, :truncated], %{count: 1}, %{})
    {ip, geo} = privacy(v, cfg.privacy)
    rid = id_bin(trace.request_id, "req")
    end_ns = trace.response_end_ns || trace.duration_ns

    summary =
      geo
      |> Map.merge(Edge.columns(Map.get(trace, :edge)))
      |> Map.merge(%{
        ts: div(trace.start_unix_ns, 1_000_000),
        request_id: rid,
        trace_id: hex(trace.trace_id),
        root_span_id: hex(trace.root_span_id),
        client_request_id: str(Map.get(trace, :client_request_id)),
        type: str(v["request.type"]),
        route: str(v["request.route"]),
        method: str(v["request.method"]),
        op: str(v["request.op"]),
        listener: str(v["request.listener"]),
        status: int(v["response.status"]),
        error_code: str(v["response.error_code"]),
        duration_us: div(end_ns, 1000),
        ttfb_us: div(trace.ttfb_ns || 0, 1000),
        post_us: div(trace.duration_ns - end_ns, 1000),
        bytes_in: int(v["request.bytes_in"]),
        bytes_out: int(v["response.bytes_out"]),
        ip: ip,
        user_agent: str(v["request.user_agent"]),
        user_id: id_bin(v["user.id"], "usr"),
        distinct_id: str(v["user.app_id"]),
        key_id: id_bin(v["auth.key_id"], "key"),
        member_id: id_bin(v["auth.member_id"], "mem"),
        ai_request_id: ai_id(v["request.type"], rid),
        model: str(v["ai.model"]),
        alias: str(v["ai.alias"]),
        provider: str(v["ai.provider"]),
        ai_cache: str(v["ai.cache"]),
        script_ids: ids(v["scripts.ids"], "scr"),
        invocation_ids: ids(for("script_invocation:" <> inv <- links, do: inv), "inv"),
        cache_hits: Enum.map(list(v["cache.hits"]), &to_string/1),
        links: links,
        span_count: length(spans),
        error_count: Enum.count(spans, &(&1.status == 2)),
        keep_reason: to_string(meta[:reason] || ""),
        partial: flag(trace.recording == :partial),
        node: Atom.to_string(node()),
        ket_version: version(),
        retention_days: meta[:ttl_days] || 7,
        source: str(v["request.source"] || Vars.source(v)),
        client_traced: flag(v["trace.client_traced"] == true),
        client_sampled: flag(v["trace.client_sampled"] == true),
        identity_verified: flag(v["user.verified"] == true)
      })

    {summary, spans}
  end

  # ---- spans ---------------------------------------------------------------------------------------------------

  defp spans(trace, policy) do
    t0 = trace.start_unix_ns
    tid = trace.trace_id
    inbound? = trace.parent_span_id != nil

    for s <- trace.spans do
      {%{"a" => attrs, "e" => events, "m" => message}, _findings} =
        PII.scrub(
          %{"a" => s.attrs, "e" => Enum.map(s.events, & &1.attrs), "m" => s.message || ""},
          :event_props,
          policy
        )

      %{
        trace_id: tid,
        span_id: s.id,
        parent: s.parent,
        trace_state: if(s.id == trace.root_span_id, do: trace.tracestate || "", else: ""),
        name: s.name,
        kind: Map.get(@kinds, s.kind, 1),
        start_ns: t0 + s.start,
        end_ns: t0 + max(s.end || s.start, s.start),
        status: if(s.status == :error, do: 2, else: 0),
        message: message,
        attrs: attrs,
        events:
          s.events
          |> Enum.zip(events)
          |> Enum.map(fn {e, a} ->
            %{"time_ns" => t0 + e.at, "name" => e.name, "attributes" => a}
          end),
        links: span_links(s.attrs, tid, inbound?)
      }
    end
  end

  # 13 §15.5: an OTel span link to the record's own exported span (script invocation and GenAI AI spans, 12 §6.3)
  defp span_links(%{"ket.link.kind" => kind, "ket.link.id" => id}, tid, inbound?)
       when kind in ["script_invocation", "ai_request"] and is_binary(id) do
    {trace, span} = Export.span_ref(kind, id, if(inbound?, do: tid))

    [
      %{
        "trace_id" => hex(trace),
        "span_id" => hex(span),
        "trace_state" => "",
        "attributes" => %{"ket.link.kind" => kind, "ket.link.id" => id},
        "dropped" => 0
      }
    ]
  end

  defp span_links(_attrs, _tid, _inbound?), do: []

  @doc false
  # the trace header's links (13 §17.1): every linked record once, at most 32 `kind:id`
  def links(spans) do
    spans
    |> Enum.flat_map(fn
      %{attrs: %{"ket.link.kind" => k, "ket.link.id" => id}} when is_binary(id) ->
        [k <> ":" <> id]

      %{attrs: %{"ket.link.ids" => ids}} when is_list(ids) ->
        Enum.filter(ids, &is_binary/1)

      _ ->
        []
    end)
    |> Enum.uniq()
    |> Enum.take(@max_links)
  end

  @doc false
  # 13 §20.2: events of the deepest spans first, then their attributes, then the deepest spans themselves
  def fit(spans) do
    if size(spans) <= @max_bytes do
      {spans, false}
    else
      depth = depths(spans)
      order = spans |> Enum.map(& &1.span_id) |> Enum.sort_by(&(-Map.get(depth, &1, 0)))

      spans =
        spans
        |> shrink(order, &%{&1 | events: []})
        |> shrink(order, &%{&1 | attrs: Map.take(&1.attrs, @keep_attrs)})
        |> drop_deepest(order)

      {spans, true}
    end
  end

  defp shrink(spans, order, fun) do
    Enum.reduce_while(order, spans, fn id, acc ->
      if size(acc) <= @max_bytes,
        do: {:halt, acc},
        else: {:cont, Enum.map(acc, &if(&1.span_id == id, do: fun.(&1), else: &1))}
    end)
  end

  defp drop_deepest([root | rest], order) do
    victims = Enum.reject(order, &(&1 == root.span_id))

    {kept, n} =
      Enum.reduce_while(victims, {rest, 0}, fn id, {acc, n} ->
        if size([root | acc]) <= @max_bytes,
          do: {:halt, {acc, n}},
          else: {:cont, {Enum.reject(acc, &(&1.span_id == id)), n + 1}}
      end)

    root = %{
      root
      | attrs: Map.merge(root.attrs, %{"ket.truncated" => true, "ket.dropped_spans" => n})
    }

    [root | kept]
  end

  defp size(spans) do
    Enum.reduce(spans, 0, fn s, acc ->
      acc + @span_overhead + byte_size(s.name) + byte_size(s.message) +
        :erlang.external_size(s.attrs) + :erlang.external_size(s.events)
    end)
  end

  defp depths(spans) do
    parents = Map.new(spans, &{&1.span_id, &1.parent})
    Map.new(spans, fn s -> {s.span_id, depth(parents, s.parent, 0)} end)
  end

  defp depth(_parents, _id, n) when n > 4096, do: n
  defp depth(parents, id, n) when is_map_key(parents, id), do: depth(parents, parents[id], n + 1)
  defp depth(_parents, _id, n), do: n

  # the `otel_spans` columns of one span (`Ket.Ingest.Rows`, 0235)
  defp span_row(s, summary, meta) do
    %{
      service_name: "ket",
      ts: div(s.start_ns, 1_000_000),
      end_ts: div(s.end_ns, 1_000_000),
      start_ns: s.start_ns,
      duration_ns: s.end_ns - s.start_ns,
      trace_id: hex(s.trace_id),
      span_id: hex(s.span_id),
      parent_span_id: hex(s.parent),
      trace_state: s.trace_state,
      flags: 1,
      name: s.name,
      kind: s.kind,
      status_code: s.status,
      status_message: s.message,
      scope_name: "ket.request",
      scope_version: summary.ket_version,
      resource_attrs:
        Jason.encode!(
          Map.new([{"service.name", "ket"}, {"ket.node", summary.node} | Edge.resource()])
        ),
      attrs: Jason.encode!(s.attrs),
      events: Jason.encode!(Enum.map(s.events, &Map.put(&1, "dropped", 0))),
      links: Jason.encode!(s.links),
      dropped: 0,
      user_id: summary.user_id,
      distinct_id: summary.distinct_id,
      session_id: <<0::128>>,
      identity_verified: summary.identity_verified,
      retention_days: meta[:ttl_days] || 7
    }
  end

  # ---- privacy -------------------------------------------------------------------------------------------------

  defp config(nil), do: EnvConfig.default()

  defp config(env_id) do
    case EnvConfig.fetch(env_id) do
      {:ok, cfg} -> cfg
      _ -> EnvConfig.default()
    end
  end

  @doc false
  # 13 §20.1: the IP per ip_mode, geo at geo_precision
  def privacy(v, privacy) do
    ip =
      case privacy.ip_mode do
        :full -> str(v["request.ip"])
        :truncate -> truncate(v["request.ip"])
        _ -> ""
      end

    geo = %{
      country: str(v["geo.country"]),
      region: str(v["geo.region"]),
      city: str(v["geo.city"]),
      asn: int(v["geo.asn"])
    }

    geo =
      case privacy.geo_precision do
        :city -> geo
        :region -> %{geo | city: ""}
        :country -> %{geo | region: "", city: ""}
        _ -> %{geo | country: "", region: "", city: "", asn: 0}
      end

    {ip, geo}
  end

  defp truncate(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, {a, b, c, _}} -> :inet.ntoa({a, b, c, 0}) |> to_string()
      {:ok, {a, b, c, _, _, _, _, _}} -> :inet.ntoa({a, b, c, 0, 0, 0, 0, 0}) |> to_string()
      _ -> ""
    end
  end

  defp truncate(_), do: ""

  # ---- values --------------------------------------------------------------------------------------------------

  defp dropped(reason),
    do: :telemetry.execute([:ket, :trace, :write_dropped], %{count: 1}, %{reason: reason})

  defp id_bin(id, prefix) when is_binary(id) do
    case Ket.ID.decode(id, prefix) do
      {:ok, bin} -> bin
      _ -> <<0::128>>
    end
  end

  defp id_bin(_id, _prefix), do: <<0::128>>

  defp ids(list, prefix) do
    for id <- list(list),
        {:ok, bin} <- [Ket.ID.decode(to_string(id), prefix)],
        uniq: true,
        do: bin
  end

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  defp hex(nil), do: ""
  defp hex(bin) when is_binary(bin), do: Base.encode16(bin, case: :lower)

  defp ai_id("ai", rid), do: rid
  defp ai_id(_type, _rid), do: <<0::128>>

  defp flag(true), do: 1
  defp flag(_), do: 0

  defp str(nil), do: ""
  defp str(s) when is_binary(s), do: s
  defp str(v), do: to_string(v)

  defp int(n) when is_integer(n) and n >= 0, do: n
  defp int(n) when is_float(n) and n >= 0, do: round(n)
  defp int(_), do: 0

  defp version, do: :ket |> Application.spec(:vsn) |> to_string()
end
