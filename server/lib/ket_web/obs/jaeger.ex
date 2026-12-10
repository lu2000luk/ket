defmodule KetWeb.Obs.Jaeger do
  @moduledoc """
  The Jaeger query API over Ket's spans (21 §5.3.2), base `/obs/v1/jaeger`, as Jaeger UI and Grafana's Jaeger
  data source call it: `GET /api/services`, `/api/services/{service}/operations`, `/api/operations`,
  `/api/traces` (`service`, `operation`, `tags`, `start`, `end`, `lookback`, `minDuration`, `maxDuration`,
  `limit`), `/api/traces/{id}` and `/api/dependencies` (empty: no service map). A search becomes a TraceQL filter
  on one span (`{ resource.service.name = … && name = … && .tag = … && duration >= … }`) and answers whole traces.
  Errors are `{"data": null, "errors": [{"code", "msg"}]}`.
  """

  alias Ket.Error
  alias Ket.Obs.TraceQL.Parser
  alias KetWeb.Obs

  @services_days 7

  @doc false
  def error(conn, %Error{} = e) do
    conn
    |> Obs.retry_after(e)
    |> Obs.json(e.status, %{
      data: nil,
      total: 0,
      limit: 0,
      offset: 0,
      errors: [%{code: e.status, msg: e.message}]
    })
  end

  @doc false
  def handle(conn, method, path, ctx) when method in ["GET", "HEAD"], do: route(conn, path, ctx)

  def handle(conn, _method, _path, _ctx),
    do: error(conn, Error.new(:method_not_allowed, "method not allowed"))

  defp route(conn, ["api", "services"], ctx), do: services(conn, ctx)

  defp route(conn, ["api", "services", svc, "operations"], ctx),
    do: operations(conn, svc, nil, :names, ctx)

  defp route(conn, ["api", "operations"], ctx) do
    case conn.query_params["service"] do
      svc when is_binary(svc) and svc != "" ->
        operations(conn, svc, conn.query_params["spanKind"], :objects, ctx)

      _ ->
        error(conn, Error.new(:invalid_input, "parameter 'service' is required"))
    end
  end

  defp route(conn, ["api", "traces"], ctx), do: search(conn, ctx)
  defp route(conn, ["api", "traces", id], ctx), do: trace(conn, id, ctx)
  defp route(conn, ["api", "dependencies"], _ctx), do: ok(conn, [])
  defp route(conn, _path, _ctx), do: error(conn, Error.new(:not_found, "404 page not found"))

  defp ok(conn, data, total \\ nil),
    do:
      Obs.json(conn, 200, %{
        data: data,
        total: total || if(is_list(data), do: length(data), else: 0),
        limit: 0,
        offset: 0,
        errors: nil
      })

  # ---- services and operations ----

  defp services(conn, ctx) do
    input = recent(ctx, %{"kind" => "tag_values", "tag" => "resource.service.name"})

    case Obs.traceql(conn, ctx, input) do
      {:ok, %{values: values}} -> ok(conn, Enum.map(values, & &1.value))
      {:error, e} -> error(conn, e)
    end
  end

  defp operations(conn, svc, kind, shape, ctx) do
    kind = if kind in Map.keys(Parser.kinds()), do: kind
    filter = "resource.service.name = #{Parser.quote_string(svc)}"
    filter = if kind, do: filter <> " && kind = #{kind}", else: filter

    input = %{"kind" => "tag_values", "tag" => "name", "query" => "{ #{filter} }"}

    case Obs.traceql(conn, ctx, recent(ctx, input)) do
      {:ok, %{values: values}} when shape == :names ->
        ok(conn, Enum.map(values, & &1.value))

      {:ok, %{values: values}} ->
        ok(conn, Enum.map(values, &%{name: &1.value, spanKind: kind || ""}))

      {:error, e} ->
        error(conn, e)
    end
  end

  # the services list has no time range: the last week, within the env's limit
  defp recent(ctx, input) do
    to = DateTime.utc_now()
    days = min(@services_days, ctx.settings["max_range_days"])

    Map.merge(input, %{
      "start" => to |> DateTime.add(-days * 86_400, :second) |> DateTime.to_iso8601(),
      "end" => DateTime.to_iso8601(to)
    })
  end

  # ---- traces ----

  defp search(conn, ctx) do
    q = conn.query_params

    with {:ok, query} <- query(q),
         {:ok, w} <- search_window(q),
         {:ok, limit} <- limit(q["limit"], ctx),
         {:ok, res} <-
           Obs.traceql(
             conn,
             ctx,
             Map.merge(w, %{"query" => query, "limit" => limit, "spss" => 1, "full" => true})
           ) do
      ok(conn, Enum.map(res.traces, &trace_json(&1.trace_id, &1.spans)))
    else
      {:error, e} -> error(conn, e)
    end
  end

  defp query(q) do
    with {:ok, svc} <- service(q["service"]),
         {:ok, tags} <- tags(q),
         {:ok, durations} <- durations(q) do
      op =
        if q["operation"] in [nil, ""],
          do: [],
          else: ["name = #{Parser.quote_string(q["operation"])}"]

      {:ok, "{ " <> Enum.join(svc ++ op ++ tags ++ durations, " && ") <> " }"}
    end
  end

  defp service(s) when is_binary(s) and s != "",
    do: {:ok, ["resource.service.name = #{Parser.quote_string(s)}"]}

  defp service(_s), do: {:error, Error.new(:invalid_input, "parameter 'service' is required")}

  # `tags={"k":"v"}` (Jaeger UI, Grafana) or repeated `tag=k:v`
  defp tags(q) do
    pairs =
      case q["tags"] do
        t when is_binary(t) and t != "" ->
          case Jason.decode(t) do
            {:ok, %{} = m} -> scalar_tags(m)
            _ -> malformed_tags()
          end

        _ ->
          {:ok, Enum.flat_map(List.wrap(q["tag"]), &tag_pair/1)}
      end

    with {:ok, pairs} <- pairs, do: Enum.reduce_while(pairs, {:ok, []}, &add_tag/2)
  end

  defp scalar_tags(m) do
    if Enum.all?(m, fn {_k, v} -> is_binary(v) or is_number(v) or is_boolean(v) end),
      do: {:ok, Enum.map(m, fn {k, v} -> {k, to_string(v)} end)},
      else: malformed_tags()
  end

  defp malformed_tags, do: {:error, Error.new(:invalid_input, "malformed 'tags' parameter")}

  defp add_tag({k, v}, {:ok, acc}) do
    case tag_cond(k, v) do
      {:ok, c} -> {:cont, {:ok, acc ++ [c]}}
      err -> {:halt, err}
    end
  end

  defp tag_pair(s) do
    case String.split(s, ":", parts: 2) do
      [k, v] -> [{k, v}]
      _ -> []
    end
  end

  defp tag_cond("error", v) when v in ["true", "false"],
    do: {:ok, if(v == "true", do: "status = error", else: "status != error")}

  defp tag_cond("span.kind", v) do
    if Map.has_key?(Parser.kinds(), v),
      do: {:ok, "kind = #{v}"},
      else: {:error, Error.new(:invalid_input, "invalid span.kind #{inspect(v)}")}
  end

  defp tag_cond(k, v) do
    if k =~ ~r/\A[A-Za-z0-9_.\-\/@]{1,256}\z/,
      do: {:ok, ".#{k} = #{Parser.quote_string(v)}"},
      else: {:error, Error.new(:invalid_input, "invalid tag #{inspect(k)}")}
  end

  defp durations(q) do
    with {:ok, min} <- duration(q["minDuration"], ">="),
         {:ok, max} <- duration(q["maxDuration"], "<="),
         do: {:ok, min ++ max}
  end

  defp duration(nil, _op), do: {:ok, []}
  defp duration("", _op), do: {:ok, []}

  defp duration(d, op) do
    case Parser.parse_duration(d) do
      {:ok, ns} -> {:ok, ["duration #{op} #{ns}ns"]}
      :error -> {:error, Error.new(:invalid_input, "invalid duration #{inspect(d)}")}
    end
  end

  # start/end in microseconds; without them `lookback` (1h, 2d, …) before now
  defp search_window(%{"start" => s} = q) when is_binary(s) and s != "",
    do: Obs.window(s, q["end"])

  defp search_window(q) do
    to = DateTime.utc_now()

    case Parser.parse_duration(lookback(q["lookback"])) do
      {:ok, ns} ->
        {:ok,
         %{
           "start" =>
             to |> DateTime.add(-div(ns, 1_000_000), :millisecond) |> DateTime.to_iso8601(),
           "end" => DateTime.to_iso8601(to)
         }}

      :error ->
        {:error, Error.new(:invalid_input, "invalid lookback")}
    end
  end

  defp lookback(nil), do: "1h"
  defp lookback("custom"), do: "1h"

  defp lookback(l) do
    case Integer.parse(l) do
      {n, "d"} -> "#{n * 24}h"
      _ -> l
    end
  end

  defp limit(nil, _ctx), do: {:ok, 20}
  defp limit("", _ctx), do: {:ok, 20}

  defp limit(v, ctx) do
    case Obs.int(v, 1, 1_000_000) do
      n when is_integer(n) -> {:ok, min(n, ctx.settings["max_traces"])}
      _ -> {:error, Error.new(:invalid_input, "invalid limit")}
    end
  end

  defp trace(conn, id, ctx) do
    case Obs.traceql(conn, ctx, %{"kind" => "trace", "trace_id" => id}) do
      {:ok, %{trace: t}} -> ok(conn, [trace_json(t.trace_id, t.spans)])
      {:error, %Error{code: :not_found}} -> error(conn, Error.new(:not_found, "trace not found"))
      {:error, e} -> error(conn, e)
    end
  end

  @doc "A trace's spans (`Ket.Otel.Read` maps, `start_ns` absolute) as Jaeger's JSON trace."
  @spec trace_json(String.t(), [map()]) :: map()
  def trace_json(tid, spans) do
    spans = Enum.map(spans, &Obs.span_ns/1)

    processes =
      spans
      |> Enum.map(&{&1.service, &1.resource})
      |> Enum.uniq()
      |> Enum.with_index(1)
      |> Map.new(fn {key, i} -> {key, "p#{i}"} end)

    %{
      traceID: tid,
      spans: Enum.map(spans, &span_json(tid, &1, processes[{&1.service, &1.resource}])),
      processes:
        Map.new(processes, fn {{svc, res}, pid} ->
          {pid, %{serviceName: svc, tags: kvs(Map.delete(res, "service.name"))}}
        end),
      warnings: nil
    }
  end

  defp span_json(tid, s, pid) do
    refs =
      if s.parent_span_id,
        do: [%{refType: "CHILD_OF", traceID: tid, spanID: s.parent_span_id}],
        else: []

    links =
      for l <- s.links, is_binary(l["trace_id"]) and is_binary(l["span_id"]) do
        %{refType: "FOLLOWS_FROM", traceID: l["trace_id"], spanID: l["span_id"]}
      end

    %{
      traceID: tid,
      spanID: s.span_id,
      operationName: s.name,
      references: refs ++ links,
      startTime: div(s.start_ns, 1000),
      duration: div(s.duration_ns, 1000),
      tags: kvs(s.attributes) ++ span_tags(s),
      logs:
        Enum.map(s.events, fn e ->
          %{
            timestamp: div(s.start_ns + e.offset_ns, 1000),
            fields: [%{key: "event", type: "string", value: e.name} | kvs(e.attributes)]
          }
        end),
      processID: pid,
      warnings: nil,
      flags: 1
    }
  end

  defp span_tags(s) do
    [
      kv("span.kind", s.kind),
      kv("otel.status_code", String.upcase(s.status)),
      s.status_message && kv("otel.status_description", s.status_message),
      s.scope && kv("otel.scope.name", s.scope),
      s.status == "error" && kv("error", true)
    ]
    |> Enum.filter(& &1)
  end

  defp kvs(map) when is_map(map), do: map |> Enum.sort() |> Enum.map(fn {k, v} -> kv(k, v) end)
  defp kvs(_), do: []

  defp kv(k, v) when is_boolean(v), do: %{key: k, type: "bool", value: v}
  defp kv(k, v) when is_integer(v), do: %{key: k, type: "int64", value: v}
  defp kv(k, v) when is_float(v), do: %{key: k, type: "float64", value: v}
  defp kv(k, v) when is_binary(v), do: %{key: k, type: "string", value: v}
  defp kv(k, v), do: %{key: k, type: "string", value: Jason.encode!(v)}
end
