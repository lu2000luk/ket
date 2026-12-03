defmodule Ket.Fixtures.Otlp do
  @moduledoc """
  OTLP requests for the receiver tests (#235): `test/support/fixtures/otlp/<signal>.json` are OTLP/JSON bodies in the
  shape the OpenTelemetry Collector's `otlphttp` exporter (`encoding: json`) sends; `proto/1` is the same request
  as the protobuf the exporter sends by default (the JSON converted to the gpb map, then encoded).
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.Otel.Decode

  @dir Path.expand("otlp", __DIR__)
  @ints ~w(startTimeUnixNano endTimeUnixNano timeUnixNano observedTimeUnixNano count bucketCounts zeroCount asInt
    intValue)
  @ids ~w(traceId spanId parentSpanId)
  @data ~w(gauge sum histogram exponentialHistogram summary)
  # the 2026-11-01 base of the fixtures' timestamps
  @base_ns 1_793_491_200_000_000_000

  for s <- ~w(traces logs metrics), do: @external_resource(Path.join(@dir, s <> ".json"))

  @doc "The OTLP/JSON request of `signal` as a map, its timestamps moved so the earliest one is `at_ns` (optional)."
  def json(signal, at_ns \\ nil) do
    map = @dir |> Path.join("#{signal}.json") |> File.read!() |> Jason.decode!()
    if at_ns, do: rebase(map, at_ns - @base_ns), else: map
  end

  @doc "The OTLP/JSON body."
  def json_body(signal, at_ns \\ nil), do: signal |> json(at_ns) |> Jason.encode!()

  @doc "The same request as protobuf."
  def proto_body(signal, at_ns \\ nil),
    do: Decode.encode(signal, proto(json(signal, at_ns)))

  @doc "An OTLP/JSON map as the gpb map protobuf encodes."
  def proto(%{} = m) do
    Map.new(m, fn {k, v} ->
      case {k, v} do
        {k, %{} = d} when k in @data -> {:data, {key(k), proto(d)}}
        {"asDouble", f} -> {:value, {:as_double, f * 1.0}}
        {"asInt", i} -> {:value, {:as_int, int(i)}}
        {k, v} when k in @ids -> {key(k), Base.decode16!(v, case: :mixed)}
        {k, v} when k in @ints -> {key(k), ints(v)}
        {"attributes", kvs} -> {:attributes, Enum.map(kvs, &kv/1)}
        {"body", any} -> {:body, any(any)}
        {k, v} -> {key(k), proto(v)}
      end
    end)
  end

  def proto(l) when is_list(l), do: Enum.map(l, &proto/1)
  def proto(v), do: v

  defp kv(%{"key" => k, "value" => v}), do: %{key: k, value: any(v)}

  defp any(%{"stringValue" => s}), do: %{value: {:string_value, s}}
  defp any(%{"boolValue" => b}), do: %{value: {:bool_value, b}}
  defp any(%{"intValue" => i}), do: %{value: {:int_value, int(i)}}
  defp any(%{"doubleValue" => f}), do: %{value: {:double_value, f * 1.0}}
  defp any(%{"bytesValue" => b}), do: %{value: {:bytes_value, Base.decode64!(b)}}

  defp any(%{"arrayValue" => %{"values" => vs}}),
    do: %{value: {:array_value, %{values: Enum.map(vs, &any/1)}}}

  defp any(%{"kvlistValue" => %{"values" => kvs}}),
    do: %{value: {:kvlist_value, %{values: Enum.map(kvs, &kv/1)}}}

  defp any(_), do: %{}

  defp key(k), do: k |> Macro.underscore() |> String.to_atom()

  defp ints(l) when is_list(l), do: Enum.map(l, &int/1)
  defp ints(v), do: int(v)

  defp int(i) when is_integer(i), do: i
  defp int(s) when is_binary(s), do: String.to_integer(s)

  defp rebase(%{} = m, shift) do
    Map.new(m, fn
      {k, v} when k in ~w(startTimeUnixNano endTimeUnixNano timeUnixNano observedTimeUnixNano) ->
        {k, Integer.to_string(int(v) + shift)}

      {k, v} ->
        {k, rebase(v, shift)}
    end)
  end

  defp rebase(l, shift) when is_list(l), do: Enum.map(l, &rebase(&1, shift))
  defp rebase(v, _shift), do: v
end
