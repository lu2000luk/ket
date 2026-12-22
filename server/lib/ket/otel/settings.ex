defmodule Ket.Otel.Settings do
  @moduledoc """
  Per-environment OTLP receiver settings (12 §6.2), stored in the environment's `settings` JSON under `"otel"` and
  read by the edge through `Ket.Ingest.EnvConfig` (`otel`, the raw map; `Ket.Ingest.EnvConfig.changed/1` reloads it
  on every node). Ops `otel_settings.get` / `otel_settings.update`.

    * `enabled` (true): off answers 403 to every OTLP request of the env
    * `accept_publishable_keys` (true): off limits OTLP traces and logs to secret keys
    * `store` (`all`): `forward_only` hands received telemetry to the forward rules (`Ket.Otel.Forward`, 21 §5.2)
      and stores none of it in the OTel tables
    * limits, each in its range: `max_items` per request (spans, log records or data points; the rest are
      rejected in `partial_success`), `max_attributes` per item and per resource (the rest are dropped and counted
      in `dropped`), `max_attribute_value_bytes` (longer strings are truncated), `max_log_body_bytes`,
      `max_span_events`, `max_span_links`, `max_series_per_metric` (new series past it are rejected,
      ingestion warning `otel_series_limit`)
    * `federation_cache_s` (30, 0..600): how long a federated answer (`Ket.Obs.Federation`, 21 §4.4) is kept in
      memory; 0 turns the cache off
    * `max_forward_rules` (32 per destination) and `max_forward_destinations` (20 per environment)
  """

  @limits [
    {"max_items", 10_000, 1, 50_000},
    {"max_attributes", 128, 1, 1024},
    {"max_attribute_value_bytes", 4096, 64, 65_536},
    {"max_log_body_bytes", 65_536, 256, 1_048_576},
    {"max_span_events", 128, 0, 1024},
    {"max_span_links", 128, 0, 1024},
    {"max_series_per_metric", 10_000, 1, 1_000_000},
    {"federation_cache_s", 30, 0, 600},
    {"max_forward_rules", 32, 1, 200},
    {"max_forward_destinations", 20, 1, 100}
  ]
  @flags [{"enabled", true}, {"accept_publishable_keys", true}]
  @stores ~w(all forward_only)

  @doc "The limits: `{key, default, min, max}`."
  def limits, do: @limits

  @doc "The `store` values, the default first."
  def stores, do: @stores

  @doc "Every setting key."
  def keys, do: ["store" | Enum.map(@flags, &elem(&1, 0)) ++ Enum.map(@limits, &elem(&1, 0))]

  @doc "The defaults."
  def defaults, do: effective(%{})

  @doc "The stored `otel` map overlaid on the defaults; out-of-range or mistyped values fall back to the default."
  @spec effective(map() | nil) :: map()
  def effective(stored) do
    s = if is_map(stored), do: stored, else: %{}

    flags =
      for {k, d} <- @flags, into: %{}, do: {k, if(is_boolean(s[k]), do: s[k], else: d)}

    base = Map.put(flags, "store", store(s["store"]))

    for {k, d, lo, hi} <- @limits, into: base do
      case s[k] do
        n when is_integer(n) and n >= lo and n <= hi -> {k, n}
        _ -> {k, d}
      end
    end
  end

  defp store(s) when s in @stores, do: s
  defp store(_), do: "all"
end
