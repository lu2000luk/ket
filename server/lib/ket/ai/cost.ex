defmodule Ket.AI.Cost do
  @moduledoc """
  Request cost in micro-USD (04 §6.1, §10.1). `compute/2` prices a normalized usage (`Ket.AI.Usage`) with catalog
  prices in micro-USD per million tokens (`price_input`, `price_output`, `price_cache_read`,
  `price_cache_write_5m`, `price_cache_write_1h`, `price_request`) and audio seconds (`audio_seconds_in/out`,
  realtime) with `price_audio_second_in/out` in micro-USD per second; missing prices count as 0. Both terms add up,
  so a realtime model whose provider reports audio inside its token counts (OpenAI Realtime, Gemini Live) is priced
  by tokens or by seconds in the catalog, never both. `of/2` is what the
  proxy records: the provider-reported cost when there is one (OpenRouter `usage.cost`), else the computed one.

  shortcut: `prices/2` has no source until the catalog (#75) lands, so only provider-reported costs are non-zero;
  #75 fills it from `Ket.AI.Catalog`.
  """

  @doc "The recorded cost of `usage` served by `provider` / `upstream_model` (0 without usage)."
  @spec of(map() | nil, map() | nil) :: non_neg_integer()
  def of(nil, _prices), do: 0
  def of(%{upstream_cost_micros: c}, _prices) when is_integer(c) and c >= 0, do: c
  def of(usage, prices), do: compute(usage, prices)

  @doc "`usage` priced with `prices` (nil: 0), rounded half up."
  @spec compute(map(), map() | nil) :: non_neg_integer()
  def compute(_usage, nil), do: 0

  def compute(usage, prices) do
    per_m =
      n(usage[:input]) * p(prices, :price_input) + n(usage[:output]) * p(prices, :price_output) +
        n(usage[:cache_read]) * p(prices, :price_cache_read) +
        n(usage[:cache_write_5m]) * p(prices, :price_cache_write_5m) +
        n(usage[:cache_write_1h]) * p(prices, :price_cache_write_1h)

    audio =
      secs(usage[:audio_seconds_in]) * p(prices, :price_audio_second_in) +
        secs(usage[:audio_seconds_out]) * p(prices, :price_audio_second_out)

    div(per_m + 500_000, 1_000_000) + round(audio) + p(prices, :price_request)
  end

  defp secs(s) when is_number(s) and s > 0, do: s
  defp secs(_), do: 0

  @doc "Catalog prices of `upstream_model` on `provider_id` (none before #75)."
  @spec prices(String.t(), String.t()) :: map() | nil
  def prices(_provider_id, _upstream_model), do: nil

  defp n(v) when is_integer(v) and v > 0, do: v
  defp n(_), do: 0

  defp p(prices, k) do
    case Map.get(prices, k) || Map.get(prices, Atom.to_string(k)) do
      v when is_integer(v) and v > 0 -> v
      _ -> 0
    end
  end
end
