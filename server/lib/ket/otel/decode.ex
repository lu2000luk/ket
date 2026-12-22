defmodule Ket.Otel.Decode do
  @moduledoc """
  OTLP request decoding and response encoding (12 §6.2). Protobuf goes through the gpb modules that
  `opentelemetry_exporter` 1.11 ships for opentelemetry-proto (`:opentelemetry_exporter_*_service_pb`, maps with
  snake_case atom keys, oneofs as `{field, value}`, enums as atoms); JSON is the OTLP/JSON mapping (lowerCamelCase
  keys, hex ids, 64-bit integers as strings or numbers, enums as integers), read leniently: the proto's snake_case
  field names and enum names are accepted too (28 §5.1). `Ket.Otel.Normalize` reads both shapes.
  """

  @mods %{
    traces: :opentelemetry_exporter_trace_service_pb,
    logs: :opentelemetry_exporter_logs_service_pb,
    metrics: :opentelemetry_exporter_metrics_service_pb
  }
  @requests %{
    traces: :export_trace_service_request,
    logs: :export_logs_service_request,
    metrics: :export_metrics_service_request
  }
  @responses %{
    traces: {:export_trace_service_response, :rejected_spans, "rejectedSpans"},
    logs: {:export_logs_service_response, :rejected_log_records, "rejectedLogRecords"},
    metrics: {:export_metrics_service_response, :rejected_data_points, "rejectedDataPoints"}
  }
  @enums %{
    kind: {:traces, :"span.SpanKind"},
    status: {:traces, :"status.StatusCode"},
    severity: {:logs, :"opentelemetry.proto.logs.v1.SeverityNumber"},
    temporality: {:metrics, :"opentelemetry.proto.metrics.v1.AggregationTemporality"}
  }

  @doc "The gpb module of a signal."
  @spec module(Ket.Otel.signal()) :: module()
  def module(signal), do: Map.fetch!(@mods, signal)

  @doc "Decodes a request body: `{:ok, map}` (see the moduledoc for its shape) or `{:error, reason}`."
  @spec decode(Ket.Otel.signal(), :proto | :json, binary()) :: {:ok, map()} | {:error, String.t()}
  def decode(signal, :proto, data) do
    {:ok, module(signal).decode_msg(data, Map.fetch!(@requests, signal))}
  rescue
    _ -> {:error, "malformed protobuf"}
  end

  def decode(_signal, :json, data) do
    case Jason.decode(data) do
      {:ok, %{} = msg} -> {:ok, msg}
      {:ok, _} -> {:error, "the JSON body is not an object"}
      {:error, _} -> {:error, "malformed JSON"}
    end
  end

  @doc "Encodes a request in protobuf (tests and fixtures)."
  @spec encode(Ket.Otel.signal(), map()) :: binary()
  def encode(signal, msg), do: module(signal).encode_msg(msg, Map.fetch!(@requests, signal))

  @doc """
  The `Export*ServiceResponse`: empty when nothing was rejected, else `partial_success` with the rejected count and
  the message.
  """
  @spec response(Ket.Otel.signal(), :proto | :json, non_neg_integer(), String.t()) :: iodata()
  def response(signal, format, rejected, message) do
    {msg, field, json_field} = Map.fetch!(@responses, signal)

    case format do
      :proto when rejected == 0 and message == "" ->
        module(signal).encode_msg(%{}, msg)

      :proto ->
        module(signal).encode_msg(
          %{partial_success: %{field => rejected, error_message: message}},
          msg
        )

      :json when rejected == 0 and message == "" ->
        "{}"

      :json ->
        Jason.encode_to_iodata!(%{
          "partialSuccess" => %{json_field => rejected, "errorMessage" => message}
        })
    end
  end

  @doc "Decodes a response (tests): `{rejected, error_message}`."
  @spec decode_response(Ket.Otel.signal(), :proto | :json, binary()) ::
          {non_neg_integer(), String.t()}
  def decode_response(signal, :proto, data) do
    {msg, field, _} = Map.fetch!(@responses, signal)
    ps = Map.get(module(signal).decode_msg(data, msg), :partial_success) || %{}
    {Map.get(ps, field, 0), Map.get(ps, :error_message, "")}
  end

  def decode_response(signal, :json, data) do
    {_, _, field} = Map.fetch!(@responses, signal)
    ps = Jason.decode!(data)["partialSuccess"] || %{}
    {ps[field] || 0, ps["errorMessage"] || ""}
  end

  @doc """
  An enum value as its number: integers pass; gpb atoms and OTLP/JSON names (`"SPAN_KIND_SERVER"`) are looked up;
  anything else is 0 (unspecified).
  """
  @spec enum(:kind | :status | :severity | :temporality, term()) :: non_neg_integer()
  def enum(_enum, v) when is_integer(v) and v >= 0 and v <= 255, do: v

  def enum(enum, v) when is_atom(v) and v not in [nil, true, false] do
    {signal, name} = Map.fetch!(@enums, enum)

    case module(signal).enum_value_by_symbol(name, v) do
      n when is_integer(n) and n >= 0 and n <= 255 -> n
      _ -> 0
    end
  rescue
    _ -> 0
  end

  def enum(enum, v) when is_binary(v) and byte_size(v) <= 64 do
    # the names exist as atoms once the gpb module is loaded, which a node that only saw JSON never did
    {signal, _} = Map.fetch!(@enums, enum)
    Code.ensure_loaded(module(signal))
    enum(enum, String.to_existing_atom(v))
  rescue
    ArgumentError -> 0
  end

  def enum(_enum, _v), do: 0
end
