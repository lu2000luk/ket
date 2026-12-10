defmodule Ket.Obs.Settings do
  @moduledoc """
  Per-environment settings of the query APIs (21 §5.3.1), stored in the environment's `settings` JSON under
  `"obs_api"`; Ops `obs_api.settings_get` / `obs_api.settings_update`.

    * one switch per API (`tempo`, `jaeger`, `loki`, `elasticsearch`, `prometheus`, `metrics`: the product metrics
      scrape; default on): off answers 403 on that API for the env
    * limits, each in its range: `max_range_days` (a trace or log query's time range), `max_metrics_range_days` (a
      metrics query's: PromQL ranges and remote read), `max_traces` (per search), `max_lines` (per log query),
      `max_series` and `max_points` (per metrics query and series), `timeout_s` (per statement), `concurrency`
      (queries in flight per key and node), `rate_per_minute` (per key and node, 429 with `Retry-After`) and
      `product_series` (the env cap on the series of enabled product metrics, 21 §5.4)
  """

  @apis ["tempo", "jaeger", "loki", "elasticsearch", "prometheus", "metrics"]
  @limits [
    {"max_range_days", 30, 1, 400},
    {"max_metrics_range_days", 400, 1, 3650},
    {"max_traces", 5000, 1, 5000},
    {"max_lines", 5000, 1, 5000},
    {"max_series", 500, 1, 10_000},
    {"max_points", 11_000, 100, 11_000},
    {"timeout_s", 30, 1, 300},
    {"concurrency", 4, 1, 64},
    {"rate_per_minute", 60, 1, 6000},
    {"product_series", 20_000, 1, 200_000}
  ]

  @doc "The APIs with a switch."
  def apis, do: @apis

  @doc "The limits: `{key, default, min, max}`."
  def limits, do: @limits

  @doc "Every setting key."
  def keys, do: @apis ++ Enum.map(@limits, &elem(&1, 0))

  @doc "The defaults."
  def defaults, do: effective(%{})

  @doc "The stored `obs_api` map overlaid on the defaults; out-of-range or mistyped values fall back to the default."
  @spec effective(map() | nil) :: map()
  def effective(stored) do
    s = if is_map(stored), do: stored, else: %{}
    flags = for k <- @apis, into: %{}, do: {k, if(is_boolean(s[k]), do: s[k], else: true)}

    for {k, d, lo, hi} <- @limits, into: flags do
      case s[k] do
        n when is_integer(n) and n >= lo and n <= hi -> {k, n}
        _ -> {k, d}
      end
    end
  end

  @doc "The effective settings of an environment row."
  @spec of(map()) :: map()
  def of(env), do: effective((env.settings || %{})["obs_api"])
end
