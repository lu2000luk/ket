defmodule Ket.Connectors.Tempo do
  @moduledoc """
  The `tempo` connector kind (12 §7.2): Grafana Tempo's HTTP API (also Grafana Cloud Traces). Settings and
  credentials: `Ket.Connectors.Observability` (`tenant` is Tempo's `X-Scope-OrgID`).

  Kind ops:

    * `trace` `[id]`: `GET api/v2/traces/<id>` (falling back to `api/traces/<id>` on older Tempo); the reply has
      the shape of Ket's own trace view (`otel.trace`): `{trace_id, start, duration_ms, span_count, error_count,
      services, spans: [{span_id, parent_span_id, name, kind, status, service, offset_ns, duration_ns, attributes,
      ...}], truncated}`, at most 5000 spans; an unknown id is `not_found`
    * `search` (also `query`, `sql.query`) `[traceql, {start, end, limit, spss}]`: `GET api/search` with `q`;
      `limit` 1..100 traces (default 20); `{traces: [{trace_id, root_service, root_name, start, duration_ms}]}`
    * `tags` `[{scope}]`: `GET api/v2/search/tags` → `{scopes: [{name, tags}]}`
    * `tag_values` / `tagValues` `[tag, {q}]`: `GET api/v2/search/tag/<tag>/values` → `{values: [{type, value}]}`
  """
  @behaviour Ket.Connectors.Driver

  alias Ket.Connectors.Observability, as: O
  alias Ket.Error

  @max_traces 100
  @max_spans 5000
  @trace_id ~r/\A[0-9a-fA-F]{1,32}\z/
  @tag ~r/\A[A-Za-z0-9_.\-:]{1,256}\z/
  @kinds %{
    0 => "unspecified",
    1 => "internal",
    2 => "server",
    3 => "client",
    4 => "producer",
    5 => "consumer"
  }

  @impl true
  def host(settings), do: O.host(settings)

  @impl true
  def validate(settings, creds), do: O.validate(settings, creds)

  @impl true
  def start(cfg), do: {:ok, cfg}

  @impl true
  def stop(_cfg), do: :ok

  @impl true
  def ping(cfg, timeout) do
    case O.get(cfg, "api/v2/search/tags", %{}, %{timeout: timeout}) do
      {:ok, %{} = body} when is_map_key(body, "scopes") -> :ok
      {:ok, _} -> {:error, "the reply is not a Tempo API result"}
      {:error, {:connect, m}} -> {:error, m}
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  @impl true
  def query(cfg, op, payload, opts), do: O.checked(fn -> run(cfg, op, payload, opts) end)

  defp run(cfg, "trace", p, opts) do
    a = O.args(p, "id")

    id = a["id"]

    unless is_binary(id) and id =~ @trace_id,
      do: throw({:invalid, "id must be a trace id (hex, at most 32 digits)"})

    id = id |> String.downcase() |> String.pad_leading(32, "0")

    case O.get(cfg, "api/v2/traces/#{id}", %{}, opts) do
      {:error, %Error{details: %{status: 404}}} -> legacy_trace(cfg, id, opts)
      {:ok, body} -> trace(id, body)
      other -> other
    end
  end

  defp run(cfg, op, p, opts) when op in ["search", "query", "sql.query"] do
    a = O.args(p, "query")

    q =
      %{"q" => O.query_string(a), "limit" => O.int(a, "limit", 1..@max_traces, 20)}
      |> then(&if(a["start"] || a["end"], do: Map.merge(&1, window(a)), else: &1))
      |> then(&if(a["spss"], do: Map.put(&1, "spss", O.int(a, "spss", 1..100, 3)), else: &1))

    case O.get(cfg, "api/search", q, opts) do
      {:ok, %{"traces" => ts}} when is_list(ts) ->
        {:ok, %{traces: ts |> Enum.take(@max_traces) |> Enum.map(&summary/1)}}

      {:ok, %{}} ->
        {:ok, %{traces: []}}

      {:ok, _} ->
        {:error, not_tempo()}

      other ->
        other
    end
  end

  defp run(cfg, "tags", p, opts) do
    a = O.args(p, "scope")
    q = if s = O.name_arg(a, "scope"), do: %{"scope" => s}, else: %{}

    case O.get(cfg, "api/v2/search/tags", q, opts) do
      {:ok, %{"scopes" => scopes}} when is_list(scopes) ->
        {:ok,
         %{
           scopes:
             for(s <- scopes, do: %{name: s["name"], tags: Enum.take(List.wrap(s["tags"]), 1000)})
         }}

      {:ok, _} ->
        {:error, not_tempo()}

      other ->
        other
    end
  end

  defp run(cfg, op, p, opts) when op in ["tag_values", "tagValues"] do
    a = O.args(p, "tag")
    tag = O.name_arg(a, "tag", true)

    unless tag =~ @tag,
      do: throw({:invalid, "tag must be a Tempo tag name like resource.service.name"})

    q = if a["q"], do: %{"q" => O.query_string(a, "q")}, else: %{}

    case O.get(cfg, "api/v2/search/tag/#{tag}/values", q, opts) do
      {:ok, %{"tagValues" => vs}} when is_list(vs) ->
        {:ok, %{values: Enum.take(vs, opts.max_rows), truncated: length(vs) > opts.max_rows}}

      {:ok, _} ->
        {:error, not_tempo()}

      other ->
        other
    end
  end

  defp run(_cfg, op, _p, _opts),
    do: throw({:invalid, "tempo connectors run trace, search, tags or tag_values, not #{op}"})

  defp legacy_trace(cfg, id, opts) do
    case O.get(cfg, "api/traces/#{id}", %{}, opts) do
      {:error, %Error{details: %{status: 404}}} ->
        {:error, Error.new(:not_found, "trace not found")}

      {:ok, body} ->
        trace(id, body)

      other ->
        other
    end
  end

  defp window(a) do
    {from, to} = O.window(a)
    %{"start" => trunc(from), "end" => trunc(Float.ceil(to))}
  end

  defp not_tempo, do: Error.new(:connector_error, "the reply is not a Tempo API result")

  defp summary(t) do
    start = int(t["startTimeUnixNano"])

    %{
      trace_id: t["traceID"],
      root_service: t["rootServiceName"],
      root_name: t["rootTraceName"],
      start: if(start, do: start / 1_000_000_000),
      duration_ms: t["durationMs"]
    }
  end

  # --- trace -------------------------------------------------------------------------------------------------------

  defp trace(id, body) do
    resources =
      List.wrap(
        get_in(body, ["trace", "resourceSpans"]) || body["batches"] || body["resourceSpans"]
      )

    spans = Enum.flat_map(resources, &resource_spans/1)

    case spans do
      [] -> {:error, Error.new(:not_found, "trace not found")}
      spans -> {:ok, shape(id, spans)}
    end
  end

  defp resource_spans(r) do
    resource = attrs(get_in(r, ["resource", "attributes"]))

    for ss <- List.wrap(r["scopeSpans"] || r["instrumentationLibrarySpans"]),
        s <- List.wrap(ss["spans"]),
        span = span(s, resource, scope_name(ss)),
        do: span
  end

  defp scope_name(ss),
    do: get_in(ss, ["scope", "name"]) || get_in(ss, ["instrumentationLibrary", "name"])

  defp shape(id, all) do
    spans = Enum.take(all, @max_spans)
    start = spans |> Enum.map(& &1.start_ns) |> Enum.min()
    finish = spans |> Enum.map(&(&1.start_ns + &1.duration_ns)) |> Enum.max()

    %{
      trace_id: id,
      start: DateTime.from_unix!(div(start, 1000), :microsecond),
      duration_ms: (finish - start) / 1_000_000,
      span_count: length(spans),
      error_count: Enum.count(spans, &(&1.status == "error")),
      services: spans |> Enum.map(& &1.service) |> Enum.uniq(),
      spans:
        Enum.map(spans, fn s ->
          s |> Map.put(:offset_ns, s.start_ns - start) |> Map.delete(:start_ns)
        end),
      truncated: length(all) > @max_spans,
      ai_requests: nil,
      crashes: nil
    }
  end

  defp span(s, resource, scope) do
    start = int(s["startTimeUnixNano"])
    finish = int(s["endTimeUnixNano"]) || start
    span_id = hex(s["spanId"])

    if start && span_id do
      status = s["status"] || %{}

      %{
        span_id: span_id,
        parent_span_id: hex(s["parentSpanId"]),
        name: s["name"] || "",
        kind: kind(s["kind"]),
        status: status(status["code"]),
        status_message: blank(status["message"]),
        service: resource["service.name"] || "unknown_service",
        scope: scope,
        ts: start |> div(1000) |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601(),
        start_ns: start,
        duration_ns: max(finish - start, 0),
        attributes: attrs(s["attributes"]),
        resource: resource,
        events: for(e <- List.wrap(s["events"]), do: event(e, start)),
        links: [],
        user_id: nil,
        distinct_id: nil,
        session_id: nil
      }
    end
  end

  defp event(e, start) do
    t = int(e["timeUnixNano"]) || start
    %{name: e["name"] || "", offset_ns: t - start, attributes: attrs(e["attributes"])}
  end

  defp kind(k) when is_integer(k), do: Map.get(@kinds, k, "unspecified")

  defp kind("SPAN_KIND_" <> k), do: String.downcase(k)
  defp kind(_k), do: "unspecified"

  defp status(c) when c in [2, "STATUS_CODE_ERROR"], do: "error"
  defp status(c) when c in [1, "STATUS_CODE_OK"], do: "ok"
  defp status(_c), do: "unset"

  defp blank(s) when is_binary(s) and s != "", do: s
  defp blank(_s), do: nil

  # OTLP/JSON ids are hex; Tempo's older JSON (jsonpb bytes) is base64
  defp hex(nil), do: nil
  defp hex(""), do: nil

  defp hex(id) when is_binary(id) do
    if id =~ ~r/\A[0-9a-fA-F]{16}([0-9a-fA-F]{16})?\z/ do
      String.downcase(id)
    else
      case Base.decode64(id) do
        {:ok, bin} when byte_size(bin) in [8, 16] -> Base.encode16(bin, case: :lower)
        _ -> nil
      end
    end
  end

  defp hex(_id), do: nil

  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp attrs(list) when is_list(list),
    do: Map.new(Enum.take(list, 256), fn a -> {to_string(a["key"]), value(a["value"], 0)} end)

  defp attrs(_), do: %{}

  defp value(_v, depth) when depth > 8, do: nil
  defp value(%{"stringValue" => s}, _d), do: s
  defp value(%{"boolValue" => b}, _d), do: b
  defp value(%{"intValue" => i}, _d), do: int(i) || i
  defp value(%{"doubleValue" => n}, _d), do: n
  defp value(%{"bytesValue" => b}, _d), do: b

  defp value(%{"arrayValue" => %{"values" => vs}}, d),
    do: Enum.map(List.wrap(vs), &value(&1, d + 1))

  defp value(%{"kvlistValue" => %{"values" => kvs}}, d),
    do: Map.new(List.wrap(kvs), fn kv -> {to_string(kv["key"]), value(kv["value"], d + 1)} end)

  defp value(_v, _d), do: nil
end
