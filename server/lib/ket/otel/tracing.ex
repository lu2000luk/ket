defmodule Ket.Otel.Tracing do
  @moduledoc """
  The env's zero-config SDK tracing settings (21 §6.1), stored in the environment's `settings` JSON under
  `"tracing"`, read by the edge through `Ket.Ingest.EnvConfig` (`tracing`) and delivered to the browser and mobile
  SDKs on `GET /f/v1/bootstrap`. Ops `tracing_settings.get` / `tracing_settings.update`.

    * `enabled` (false): the SDKs record spans only when on (and the user consented)
    * `sample` (1.0): the share of sessions traced, bucketed on the session uuid like the SDK's `sampleRate`
    * `propagate_origins` (`["self"]`): origins whose requests get `traceparent`; `self` is the page's own
      origin, `*.` a subdomain wildcard; Ket's own host is always included by the SDK
    * `browser` and `mobile`: one switch per instrumentation
    * `event_trace_ids` (true): events tracked inside an active span carry `$trace_id` and `$span_id`
  """

  @browser [
    {"page_load", true},
    {"fetch", true},
    {"xhr", true},
    {"routes", true},
    {"vitals", true},
    {"interactions", false},
    {"long_tasks", false},
    {"resources", false}
  ]
  @mobile [{"app_start", true}, {"screens", true}, {"http", true}, {"frames", true}]
  @max_origins 50
  # an origin: `self`, or scheme://host[:port] with an optional leading `*.` label
  @origin ~r/\A(self|https?:\/\/(\*\.)?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*(:\d{1,5})?)\z/

  @doc "The switches of a part: `{key, default}`."
  def parts(:browser), do: @browser
  def parts(:mobile), do: @mobile

  @doc "The most propagate origins an env may list."
  def max_origins, do: @max_origins

  @doc "The defaults."
  def defaults, do: effective(%{})

  @doc "The stored `tracing` map overlaid on the defaults; mistyped or out-of-range values fall back to the default."
  @spec effective(map() | nil) :: map()
  def effective(stored) do
    s = if is_map(stored), do: stored, else: %{}

    %{
      "enabled" => bool(s["enabled"], false),
      "sample" => sample(s["sample"]),
      "propagate_origins" => origins(s["propagate_origins"]),
      "browser" => switches(s["browser"], @browser),
      "mobile" => switches(s["mobile"], @mobile),
      "event_trace_ids" => bool(s["event_trace_ids"], true)
    }
  end

  @doc """
  Validates an update (string keys, any subset): `{:ok, merged}` over `stored`, or `{:error, message}` naming the
  first bad field. Part maps merge switch by switch.
  """
  @spec merge(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def merge(stored, given) do
    old = effective(stored)

    Enum.reduce_while(given, {:ok, old}, fn {k, v}, {:ok, acc} ->
      case check(k, v, acc) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, k, value)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp check(k, v, _acc) when k in ["enabled", "event_trace_ids"] do
    if is_boolean(v), do: {:ok, v}, else: {:error, "#{k} must be a boolean"}
  end

  defp check("sample", v, _acc) when is_number(v) and v >= 0 and v <= 1, do: {:ok, v / 1}
  defp check("sample", _v, _acc), do: {:error, "sample must be a number from 0 to 1"}

  defp check("propagate_origins", v, _acc) when is_list(v) and length(v) <= @max_origins do
    if Enum.all?(v, &(is_binary(&1) and Regex.match?(@origin, &1))),
      do: {:ok, Enum.uniq(v)},
      else:
        {:error,
         "propagate_origins must list self or origins like https://api.example.com or https://*.example.com"}
  end

  defp check("propagate_origins", _v, _acc),
    do: {:error, "propagate_origins must list at most #{@max_origins} origins"}

  defp check(part, v, acc) when part in ["browser", "mobile"] and is_map(v) do
    known = Enum.map(parts(String.to_existing_atom(part)), &elem(&1, 0))

    case Enum.find(v, fn {k, b} -> k not in known or not is_boolean(b) end) do
      nil -> {:ok, Map.merge(acc[part], v)}
      {k, _} -> {:error, "#{part}.#{k} must be one of #{Enum.join(known, ", ")} with a boolean"}
    end
  end

  defp check(part, _v, _acc) when part in ["browser", "mobile"],
    do: {:error, "#{part} must be an object of switches"}

  defp check(k, _v, _acc), do: {:error, "unknown setting #{k}"}

  defp bool(v, _d) when is_boolean(v), do: v
  defp bool(_, d), do: d

  defp sample(n) when is_number(n) and n >= 0 and n <= 1, do: n / 1
  defp sample(_), do: 1.0

  defp origins(l) when is_list(l) and length(l) <= @max_origins do
    if Enum.all?(l, &(is_binary(&1) and Regex.match?(@origin, &1))), do: l, else: ["self"]
  end

  defp origins(_), do: ["self"]

  defp switches(m, defaults) do
    m = if is_map(m), do: m, else: %{}
    for {k, d} <- defaults, into: %{}, do: {k, bool(m[k], d)}
  end
end
