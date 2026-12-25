defmodule Ket.Integrations.Obs.Otlp do
  @moduledoc """
  OTLP/JSON for the observability kinds (21 §4.2): `request/2` builds an export request from normalized items
  (what a kind's `pull/3` returns, the shape `Ket.Otel.Normalize` reads), `spans/1`, `logs/1` and `points/1` read
  one back (export encoders, federated answers), `fix/1` turns Tempo's older JSON (`batches`, base64 ids) into
  OTLP/JSON.

  Normalized items (string keys):
    * span: `trace_id`, `span_id`, `parent_span_id` (hex), `name`, `kind` (0..5), `status_code` (0..2),
      `status_message`, `service`, `start_ns`, `end_ns`, `attributes`, `resource` (maps of scalars), `events`
      (`[%{"time_ns", "name", "attributes"}]`), optional `links` (`[%{"trace_id", "span_id", "attributes"}]`)
    * log: `time_ns`, `service`, `severity_number`, `severity_text`, `body`, `trace_id`, `span_id`, `attributes`,
      `resource`
    * point: `name`, `service`, `labels`, `unit`, `ts_ms`, `value` (a gauge point)
  """

  @kinds %{
    0 => "unspecified",
    1 => "internal",
    2 => "server",
    3 => "client",
    4 => "producer",
    5 => "consumer"
  }
  @statuses %{0 => "unset", 1 => "ok", 2 => "error"}

  @doc "Span kind names by OTLP number."
  def kinds, do: @kinds

  @doc "The OTLP number of a span kind name (`server`, `SPAN_KIND_SERVER`, `SERVER`)."
  def kind_number(n) when is_integer(n) and n in 0..5, do: n

  def kind_number(s) when is_binary(s) do
    name = s |> String.downcase() |> String.replace_prefix("span_kind_", "")
    Enum.find_value(@kinds, 0, fn {n, k} -> if k == name, do: n end)
  end

  def kind_number(_), do: 0

  @doc """
  An OTLP/JSON export request of `signal` from normalized items; `scope` names the instrumentation scope of traces
  (`ket.import` for pulled items, `ket` for Ket's own spans).
  """
  @spec request(String.t(), [map()], String.t()) :: map()
  def request(signal, items, scope \\ "ket.import")

  def request("traces", spans, scope) do
    %{
      "resourceSpans" =>
        for {{service, resource}, group} <-
              Enum.group_by(spans, &{&1["service"], &1["resource"] || %{}}) do
          %{
            "resource" => %{
              "attributes" => kv(Map.put(resource, "service.name", service || "unknown_service"))
            },
            "scopeSpans" => [
              %{"scope" => %{"name" => scope}, "spans" => Enum.map(group, &span/1)}
            ]
          }
        end
    }
  end

  def request("logs", records, _scope) do
    %{
      "resourceLogs" =>
        for {{service, resource}, group} <-
              Enum.group_by(records, &{&1["service"], &1["resource"] || %{}}) do
          %{
            "resource" => %{
              "attributes" => kv(Map.put(resource, "service.name", service || "unknown_service"))
            },
            "scopeLogs" => [
              %{"scope" => %{"name" => "ket.import"}, "logRecords" => Enum.map(group, &log/1)}
            ]
          }
        end
    }
  end

  def request("metrics", points, _scope) do
    %{
      "resourceMetrics" =>
        for {service, group} <- Enum.group_by(points, & &1["service"]) do
          metrics =
            for {{name, unit}, ps} <- Enum.group_by(group, &{&1["name"], &1["unit"] || ""}) do
              %{
                "name" => name,
                "unit" => unit,
                "gauge" => %{
                  "dataPoints" =>
                    for p <- ps do
                      %{
                        "attributes" => kv(p["labels"] || %{}),
                        "timeUnixNano" => Integer.to_string(p["ts_ms"] * 1_000_000),
                        "asDouble" => p["value"] * 1.0
                      }
                    end
                }
              }
            end

          %{
            "resource" => %{"attributes" => kv(%{"service.name" => service || "unknown_service"})},
            "scopeMetrics" => [%{"scope" => %{"name" => "ket.import"}, "metrics" => metrics}]
          }
        end
    }
  end

  defp span(s) do
    start = s["start_ns"]

    %{
      "traceId" => s["trace_id"],
      "spanId" => s["span_id"],
      "parentSpanId" => text(s["parent_span_id"]),
      "name" => text(s["name"]),
      "kind" => kind_number(s["kind"]),
      "startTimeUnixNano" => Integer.to_string(start),
      "endTimeUnixNano" => Integer.to_string(either(s["end_ns"], start)),
      "attributes" => kv(map(s["attributes"])),
      "events" =>
        for(
          e <- List.wrap(s["events"]),
          do: %{
            "timeUnixNano" => Integer.to_string(either(e["time_ns"], start)),
            "name" => text(e["name"]),
            "attributes" => kv(map(e["attributes"]))
          }
        ),
      "status" => %{"code" => either(s["status_code"], 0), "message" => text(s["status_message"])}
    }
    |> put_links(s["links"])
  end

  defp put_links(span, [_ | _] = links),
    do:
      Map.put(
        span,
        "links",
        for(
          l <- links,
          do: %{
            "traceId" => l["trace_id"],
            "spanId" => l["span_id"],
            "attributes" => kv(map(l["attributes"]))
          }
        )
      )

  defp put_links(span, _links), do: span

  defp log(r) do
    %{
      "timeUnixNano" => Integer.to_string(r["time_ns"]),
      "observedTimeUnixNano" => Integer.to_string(r["time_ns"]),
      "severityNumber" => r["severity_number"] || 0,
      "severityText" => r["severity_text"] || "",
      "body" => %{"stringValue" => r["body"] || ""},
      "attributes" => kv(r["attributes"] || %{}),
      "traceId" => r["trace_id"] || "",
      "spanId" => r["span_id"] || ""
    }
  end

  @doc "An OTLP/JSON attribute list of a map (keys sorted, values as `AnyValue`)."
  def kv(map) do
    for {k, v} <- Enum.sort(map), v != nil, do: %{"key" => to_string(k), "value" => any(v)}
  end

  defp any(v) when is_binary(v), do: %{"stringValue" => v}
  defp any(v) when is_boolean(v), do: %{"boolValue" => v}
  defp any(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  defp any(v) when is_float(v), do: %{"doubleValue" => v}
  defp any(v) when is_list(v), do: %{"arrayValue" => %{"values" => Enum.map(v, &any/1)}}
  defp any(%{} = m), do: %{"kvlistValue" => %{"values" => kv(m)}}
  defp any(v), do: %{"stringValue" => to_string(v)}

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc "The spans of an OTLP/JSON traces request as normalized items."
  @spec spans(map()) :: [map()]
  def spans(req) do
    for r <- List.wrap(req["resourceSpans"]),
        res = attrs(get_in(r, ["resource", "attributes"])),
        ss <- List.wrap(r["scopeSpans"]),
        s <- List.wrap(ss["spans"]),
        do: read_span(s, res)
  end

  defp read_span(s, res) do
    start = either(int(s["startTimeUnixNano"]), 0)
    status = map(s["status"])

    %{
      "trace_id" => s["traceId"],
      "span_id" => s["spanId"],
      "parent_span_id" => blank(s["parentSpanId"]),
      "name" => text(s["name"]),
      "kind" => kind_number(s["kind"]),
      "status_code" => status_code(status["code"]),
      "status_message" => text(status["message"]),
      "service" => either(res["service.name"], "unknown_service"),
      "start_ns" => start,
      "end_ns" => either(int(s["endTimeUnixNano"]), start),
      "attributes" => attrs(s["attributes"]),
      "resource" => Map.delete(res, "service.name"),
      "events" =>
        for(
          e <- List.wrap(s["events"]),
          do: %{
            "time_ns" => either(int(e["timeUnixNano"]), start),
            "name" => text(e["name"]),
            "attributes" => attrs(e["attributes"])
          }
        )
    }
  end

  @doc "The log records of an OTLP/JSON logs request as normalized items."
  @spec logs(map()) :: [map()]
  def logs(req) do
    for r <- List.wrap(req["resourceLogs"]),
        res = attrs(get_in(r, ["resource", "attributes"])),
        sl <- List.wrap(r["scopeLogs"]),
        l <- List.wrap(sl["logRecords"]) do
      %{
        "time_ns" => int(l["timeUnixNano"]) || int(l["observedTimeUnixNano"]) || 0,
        "service" => res["service.name"] || "unknown_service",
        "severity_number" => l["severityNumber"] || 0,
        "severity_text" => l["severityText"] || "",
        "body" => body(l["body"]),
        "trace_id" => blank(l["traceId"]),
        "span_id" => blank(l["spanId"]),
        "attributes" => attrs(l["attributes"]),
        "resource" => Map.delete(res, "service.name")
      }
    end
  end

  @doc "The gauge and sum points of an OTLP/JSON metrics request as normalized items (other kinds are skipped)."
  @spec points(map()) :: [map()]
  def points(req) do
    for {item, _data, p} <- data_points(req, ~w(gauge sum)),
        do: Map.put(item, "value", number(p["asDouble"] || p["asInt"]))
  end

  @doc """
  Every point of an OTLP/JSON metrics request as single values, for a vendor without histograms: normalized items with
  `delta` (the value counts what happened since the point's start) and `interval_s` (since when, nil when unknown). A
  histogram or summary gives `<name>.count` and `.sum`, and `.min` and `.max` when it has them.
  """
  @spec measures(map()) :: [map()]
  def measures(req) do
    for {item, data, p} <-
          data_points(req, ~w(gauge sum histogram exponentialHistogram summary)),
        {suffix, value, adds?, unit} <- values(p, item["unit"]),
        value != nil do
      delta? = adds? and data["aggregationTemporality"] in [1, "AGGREGATION_TEMPORALITY_DELTA"]

      Map.merge(item, %{
        "name" => item["name"] <> suffix,
        "unit" => unit,
        "value" => number(value),
        "delta" => delta?,
        "interval_s" => if(delta?, do: interval_s(p))
      })
    end
  end

  # {name suffix, value, whether values of consecutive points add up, unit}
  defp values(%{"count" => count} = p, unit),
    do: [
      {".count", count, true, ""},
      {".sum", p["sum"], true, unit},
      {".min", p["min"], false, unit},
      {".max", p["max"], false, unit}
    ]

  defp values(p, unit), do: [{"", p["asDouble"] || p["asInt"], true, unit}]

  defp interval_s(p) do
    case {int(p["startTimeUnixNano"]), int(p["timeUnixNano"])} do
      {start, stop} when is_integer(start) and start > 0 and stop > start ->
        max(round((stop - start) / 1_000_000_000), 1)

      _ ->
        nil
    end
  end

  # {the item without its value, the metric's data, the data point}
  defp data_points(req, fields) do
    for r <- List.wrap(req["resourceMetrics"]),
        res = attrs(get_in(r, ["resource", "attributes"])),
        sm <- List.wrap(r["scopeMetrics"]),
        m <- List.wrap(sm["metrics"]),
        data = Enum.find_value(fields, &m[&1]),
        is_map(data),
        p <- List.wrap(data["dataPoints"]),
        t = int(p["timeUnixNano"]),
        is_integer(t) do
      item = %{
        "name" => m["name"],
        "unit" => m["unit"] || "",
        "service" => res["service.name"] || "unknown_service",
        "labels" => Map.new(attrs(p["attributes"]), fn {k, v} -> {k, to_string(v)} end),
        "ts_ms" => div(t, 1_000_000)
      }

      {item, data, p}
    end
  end

  @doc "A normalized span as a `Ket.Obs.Query` result span."
  def view(s) do
    %{
      "trace_id" => s["trace_id"],
      "span_id" => s["span_id"],
      "parent_span_id" => s["parent_span_id"],
      "name" => s["name"],
      "kind" => Map.get(@kinds, s["kind"], "unspecified"),
      "status" => Map.get(@statuses, s["status_code"], "unset"),
      "service" => s["service"],
      "start_ns" => s["start_ns"],
      "duration_ns" => max(s["end_ns"] - s["start_ns"], 0),
      "attributes" => s["attributes"]
    }
  end

  @doc """
  Tempo's trace JSON as an OTLP/JSON traces request: `trace.resourceSpans`, `batches` or `resourceSpans`;
  `instrumentationLibrarySpans` as `scopeSpans`; base64 (jsonpb) ids as hex.
  """
  @spec fix(map()) :: map()
  def fix(body) do
    rs = get_in(body, ["trace", "resourceSpans"]) || body["batches"] || body["resourceSpans"]
    %{"resourceSpans" => Enum.map(List.wrap(rs), &fix_resource/1)}
  end

  defp fix_resource(r) do
    scopes = List.wrap(r["scopeSpans"] || r["instrumentationLibrarySpans"])
    %{"resource" => map(r["resource"]), "scopeSpans" => Enum.map(scopes, &fix_scope/1)}
  end

  defp fix_scope(ss) do
    %{
      "scope" => ss["scope"] || ss["instrumentationLibrary"] || %{},
      "spans" => Enum.map(List.wrap(ss["spans"]), &fix_span/1)
    }
  end

  defp fix_span(s) do
    Map.merge(s, %{
      "traceId" => hex(s["traceId"]),
      "spanId" => hex(s["spanId"]),
      "parentSpanId" => text(hex(s["parentSpanId"]))
    })
  end

  @doc "A hex id from OTLP/JSON hex or jsonpb base64; nil when neither."
  def hex(nil), do: nil
  def hex(""), do: nil

  def hex(id) when is_binary(id) do
    if id =~ ~r/\A[0-9a-fA-F]{16}([0-9a-fA-F]{16})?\z/ do
      String.downcase(id)
    else
      case Base.decode64(id) do
        {:ok, bin} when byte_size(bin) in [8, 16] -> Base.encode16(bin, case: :lower)
        _ -> nil
      end
    end
  end

  def hex(_), do: nil

  @doc "An OTLP/JSON attribute list as a map of scalars, lists and maps."
  def attrs(list) when is_list(list),
    do: Map.new(Enum.take(list, 256), fn a -> {to_string(a["key"]), value(a["value"], 0)} end)

  def attrs(_), do: %{}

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

  defp body(%{"stringValue" => s}), do: s
  defp body(nil), do: ""
  defp body(v), do: Jason.encode!(value(v, 0))

  defp status_code(c) when c in [2, "STATUS_CODE_ERROR"], do: 2
  defp status_code(c) when c in [1, "STATUS_CODE_OK"], do: 1
  defp status_code(_), do: 0

  defp blank(""), do: nil
  defp blank(v), do: v

  # nil-safe defaults (one clause each instead of `||` chains)
  defp text(nil), do: ""
  defp text(v), do: v

  defp either(nil, default), do: default
  defp either(v, _default), do: v

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  @doc "An integer from an OTLP/JSON 64-bit field (number or string); nil otherwise."
  def int(n) when is_integer(n), do: n

  def int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  def int(_), do: nil

  defp number(n) when is_number(n), do: n * 1.0
  defp number(s) when is_binary(s), do: (int(s) || 0) * 1.0
  defp number(_), do: 0.0
end
