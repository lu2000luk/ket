defmodule Ket.Fixtures.Cloudflare do
  @moduledoc """
  OTLP/JSON requests as Cloudflare Workers Observability documents them (28 §3.1–§3.2, §24), in
  `test/support/fixtures/cloudflare/<signal>.json`: a root `fetch` span with every common attribute and an error
  outcome but no status, a KV span and an outbound fetch of the same invocation without `service.name` (Cloudflare's
  known bug), a cron run of a second worker and a span that names no worker; `console.*` records and an invocation log.

  `body/3` moves the timestamps (`at_ns`) and can rewrite the request in the proto's own JSON names (`:snake`:
  snake_case fields, enum names, integers as numbers instead of strings).
  """
  use Boundary, check: [in: false, out: false]

  @dir Path.expand("cloudflare", __DIR__)
  @base_ns 1_793_491_200_000_000_000
  for s <- ~w(traces logs), do: @external_resource(Path.join(@dir, s <> ".json"))

  @kinds %{0 => "UNSPECIFIED", 1 => "INTERNAL", 2 => "SERVER", 3 => "CLIENT", 5 => "CONSUMER"}
  @codes %{0 => "UNSET", 1 => "OK", 2 => "ERROR"}
  @severities %{9 => "INFO", 13 => "WARN", 17 => "ERROR"}

  @doc "The request of `signal` (`:traces` | `:logs`) as JSON, its first timestamp at `at_ns`."
  def body(signal, form \\ :camel, at_ns \\ @base_ns) do
    map = @dir |> Path.join("#{signal}.json") |> File.read!() |> Jason.decode!()
    map = shift(map, at_ns - @base_ns)
    Jason.encode!(if form == :snake, do: snake(map), else: map)
  end

  @doc "The records of the Logpush fixture of `dataset` (28 §11), `logpush/<dataset>.ndjson`."
  def logpush(dataset) do
    [@dir, "logpush", dataset <> ".ndjson"]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  defp shift(%{} = m, by) do
    Map.new(m, fn {k, v} ->
      if String.ends_with?(k, "UnixNano"),
        do: {k, to_string(String.to_integer(v) + by)},
        else: {k, shift(v, by)}
    end)
  end

  defp shift(l, by) when is_list(l), do: Enum.map(l, &shift(&1, by))
  defp shift(v, _by), do: v

  defp snake(%{} = m) do
    Map.new(m, fn
      {"kind", v} -> {"kind", "SPAN_KIND_" <> @kinds[v]}
      {"code", v} -> {"code", "STATUS_CODE_" <> @codes[v]}
      {"severityNumber", v} -> {"severity_number", "SEVERITY_NUMBER_" <> @severities[v]}
      {"intValue", v} -> {"int_value", String.to_integer(to_string(v))}
      {k, v} -> {Macro.underscore(k), if(nano?(k), do: String.to_integer(v), else: snake(v))}
    end)
  end

  defp snake(l) when is_list(l), do: Enum.map(l, &snake/1)
  defp snake(v), do: v

  defp nano?(k), do: String.ends_with?(k, "UnixNano")
end
