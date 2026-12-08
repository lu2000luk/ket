defmodule KetWeb.Obs.Otlp do
  @moduledoc """
  A trace's spans (`Ket.Otel.Read` span maps with an absolute `start_ns`) as OTLP, the shape Tempo's trace-by-id
  endpoints answer (21 §5.3.2): `json/2` is the OTLP/JSON `resourceSpans` list (enums as their proto names, like
  Tempo); `proto/2` the protobuf `tempopb.Trace` (field 1 `batches` = OTLP `ResourceSpans`, so the bytes of an
  `ExportTraceServiceRequest`), and `proto_v2/2` wraps it as `tempopb.TraceByIDResponse`.
  """

  alias Ket.Otel.Decode

  @kinds %{
    "unspecified" => 0,
    "internal" => 1,
    "server" => 2,
    "client" => 3,
    "producer" => 4,
    "consumer" => 5
  }
  @kind_names %{
    0 => "SPAN_KIND_UNSPECIFIED",
    1 => "SPAN_KIND_INTERNAL",
    2 => "SPAN_KIND_SERVER",
    3 => "SPAN_KIND_CLIENT",
    4 => "SPAN_KIND_PRODUCER",
    5 => "SPAN_KIND_CONSUMER"
  }
  @statuses %{"unset" => 0, "ok" => 1, "error" => 2}
  @status_names %{0 => "STATUS_CODE_UNSET", 1 => "STATUS_CODE_OK", 2 => "STATUS_CODE_ERROR"}

  @doc "OTLP/JSON `resourceSpans` of the spans (grouped by resource and scope)."
  @spec json(String.t(), [map()]) :: [map()]
  def json(tid, spans) do
    for {{res, scope}, group} <- groups(spans) do
      %{
        "resource" => %{"attributes" => kvs_json(res)},
        "scopeSpans" => [
          %{
            "scope" => %{"name" => scope || ""},
            "spans" => Enum.map(group, &span_json(tid, &1))
          }
        ]
      }
    end
  end

  defp span_json(tid, s) do
    kind = Map.get(@kinds, s.kind, 0)
    code = Map.get(@statuses, s.status, 0)

    %{
      "traceId" => tid,
      "spanId" => s.span_id,
      "parentSpanId" => s.parent_span_id || "",
      "name" => s.name,
      "kind" => @kind_names[kind],
      "startTimeUnixNano" => Integer.to_string(s.start_ns),
      "endTimeUnixNano" => Integer.to_string(s.start_ns + s.duration_ns),
      "attributes" => kvs_json(s.attributes),
      "events" =>
        Enum.map(s.events, fn e ->
          %{
            "timeUnixNano" => Integer.to_string(s.start_ns + e.offset_ns),
            "name" => e.name,
            "attributes" => kvs_json(e.attributes)
          }
        end),
      "links" =>
        Enum.map(s.links, fn l ->
          %{
            "traceId" => l["trace_id"] || "",
            "spanId" => l["span_id"] || "",
            "attributes" => kvs_json(l["attributes"] || %{})
          }
        end),
      "status" => status_json(code, s.status_message)
    }
  end

  defp status_json(code, nil), do: %{"code" => @status_names[code]}
  defp status_json(code, msg), do: %{"code" => @status_names[code], "message" => msg}

  @doc "A map of attributes as OTLP/JSON `KeyValue`s, sorted by key."
  @spec kvs_json(map()) :: [map()]
  def kvs_json(map) when is_map(map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> %{"key" => k, "value" => any_json(v)} end)

  def kvs_json(_), do: []

  @doc "One value as an OTLP/JSON `AnyValue`."
  @spec any_json(term()) :: map()
  def any_json(v) when is_binary(v), do: %{"stringValue" => v}
  def any_json(v) when is_boolean(v), do: %{"boolValue" => v}
  def any_json(v) when is_integer(v), do: %{"intValue" => Integer.to_string(v)}
  def any_json(v) when is_float(v), do: %{"doubleValue" => v}
  def any_json(v) when is_list(v), do: %{"arrayValue" => %{"values" => Enum.map(v, &any_json/1)}}
  def any_json(v) when is_map(v), do: %{"kvlistValue" => %{"values" => kvs_json(v)}}
  def any_json(nil), do: %{}
  def any_json(v), do: %{"stringValue" => to_string(v)}

  @doc "The spans as protobuf `tempopb.Trace`."
  @spec proto(String.t(), [map()]) :: binary()
  def proto(tid, spans) do
    rs =
      for {{res, scope}, group} <- groups(spans) do
        %{
          resource: %{attributes: kvs_proto(res)},
          scope_spans: [
            %{scope: %{name: scope || ""}, spans: Enum.map(group, &span_proto(tid, &1))}
          ]
        }
      end

    Decode.encode(:traces, %{resource_spans: rs})
  end

  @doc "The spans as protobuf `tempopb.TraceByIDResponse` (the trace in field 1)."
  @spec proto_v2(String.t(), [map()]) :: binary()
  def proto_v2(tid, spans) do
    trace = proto(tid, spans)
    IO.iodata_to_binary([<<0x0A>>, varint(byte_size(trace)), trace])
  end

  defp varint(n) when n < 0x80, do: <<n>>
  defp varint(n), do: [<<Bitwise.bor(Bitwise.band(n, 0x7F), 0x80)>>, varint(Bitwise.bsr(n, 7))]

  defp span_proto(tid, s) do
    %{
      trace_id: hex(tid),
      span_id: hex(s.span_id),
      parent_span_id: hex(s.parent_span_id || ""),
      name: s.name,
      kind: Map.get(@kinds, s.kind, 0),
      start_time_unix_nano: s.start_ns,
      end_time_unix_nano: s.start_ns + s.duration_ns,
      attributes: kvs_proto(s.attributes),
      events:
        Enum.map(s.events, fn e ->
          %{
            time_unix_nano: s.start_ns + e.offset_ns,
            name: e.name,
            attributes: kvs_proto(e.attributes)
          }
        end),
      links:
        Enum.map(s.links, fn l ->
          %{
            trace_id: hex(l["trace_id"] || ""),
            span_id: hex(l["span_id"] || ""),
            attributes: kvs_proto(l["attributes"] || %{})
          }
        end),
      status: %{code: Map.get(@statuses, s.status, 0), message: s.status_message || ""}
    }
  end

  defp kvs_proto(map) when is_map(map),
    do: map |> Enum.sort() |> Enum.map(fn {k, v} -> %{key: k, value: any_proto(v)} end)

  defp kvs_proto(_), do: []

  defp any_proto(v) when is_binary(v), do: %{value: {:string_value, v}}
  defp any_proto(v) when is_boolean(v), do: %{value: {:bool_value, v}}
  defp any_proto(v) when is_integer(v), do: %{value: {:int_value, v}}
  defp any_proto(v) when is_float(v), do: %{value: {:double_value, v}}

  defp any_proto(v) when is_list(v),
    do: %{value: {:array_value, %{values: Enum.map(v, &any_proto/1)}}}

  defp any_proto(v) when is_map(v), do: %{value: {:kvlist_value, %{values: kvs_proto(v)}}}
  defp any_proto(nil), do: %{}
  defp any_proto(v), do: %{value: {:string_value, to_string(v)}}

  defp hex(s) do
    case Base.decode16(s, case: :mixed) do
      {:ok, bin} -> bin
      :error -> <<>>
    end
  end

  # one resource per distinct resource map, one scope per name, spans in start order
  defp groups(spans) do
    spans
    |> Enum.group_by(&{&1.resource, &1.scope})
    |> Enum.sort_by(fn {_k, [s | _]} -> s.start_ns end)
  end
end
