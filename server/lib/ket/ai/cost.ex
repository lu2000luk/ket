defmodule Ket.AI.Cost do
  @moduledoc """
  Request cost in micro-USD (04 §6.1, §10.1). `compute/2` prices a normalized usage (`Ket.AI.Usage`) with catalog
  prices in micro-USD per million tokens (`price_input`, `price_output`, `price_cache_read`,
  `price_cache_write_5m`, `price_cache_write_1h`, `price_request`); missing prices count as 0. `of/2` is what the
  proxy records: the provider-reported cost when there is one (OpenRouter `usage.cost`), else the computed one.
  `prices/3` reads the catalog entry of a target in the env snapshot (`Ket.AI.Catalog`, project overrides merged).

  `charge/4` (04 §25.4) is what a finished request costs the env: `provider` (what the provider charges), `cost`
  (what budgets and spend count) and `insured`. **Zero-completion insurance**: a request that ended with no output
  tokens and a provider error or an empty response (`status` `:ok`, `:error` or `:upstream_error`) is insured:
  `cost` 0, `provider` still recorded. A client abort is never insured.
  """

  @insured_statuses [:ok, :error, :upstream_error]

  @doc "The recorded cost of `usage` served by `provider` / `upstream_model` (0 without usage)."
  @spec of(map() | nil, map() | nil) :: non_neg_integer()
  def of(nil, _prices), do: 0
  def of(%{upstream_cost_micros: c}, _prices) when is_integer(c) and c >= 0, do: c
  def of(usage, prices), do: compute(usage, prices)

  @doc "`usage` priced with `prices` (nil: 0), rounded half up."
  @spec compute(map(), map() | nil) :: non_neg_integer()
  def compute(_usage, nil), do: 0

  def compute(usage, prices) do
    div(input_part(usage, prices) + output_part(usage, prices) + 500_000, 1_000_000) +
      p(prices, :price_request)
  end

  @doc """
  The prompt and completion parts of `compute/2` in micro-USD (`{prompt, completion}`, the request price in the
  prompt part) and the cache discount: what the cache reads saved against the uncached input price.
  """
  @spec breakdown(map() | nil, map() | nil) :: %{
          prompt: non_neg_integer(),
          completion: non_neg_integer(),
          cache_discount: non_neg_integer()
        }
  def breakdown(nil, _prices), do: %{prompt: 0, completion: 0, cache_discount: 0}

  # the parts split `of/2` (one rounding, so they sum to it, provider-reported cost included) by the priced shares,
  # by token counts without prices
  def breakdown(usage, prices) do
    total = of(usage, prices)
    {inp, out} = shares(usage, prices)
    prompt = if inp + out == 0, do: total, else: div(2 * total * inp + inp + out, 2 * (inp + out))
    saved = n(usage[:cache_read]) * max(p(prices, :price_input) - p(prices, :price_cache_read), 0)
    %{prompt: prompt, completion: total - prompt, cache_discount: div(saved + 500_000, 1_000_000)}
  end

  defp shares(usage, prices) do
    case {input_part(usage, prices) + p(prices, :price_request) * 1_000_000,
          output_part(usage, prices)} do
      {0, 0} -> {n(usage[:input]) + n(usage[:cache_read]), n(usage[:output])}
      priced -> priced
    end
  end

  defp input_part(usage, prices),
    do:
      n(usage[:input]) * p(prices, :price_input) +
        n(usage[:cache_read]) * p(prices, :price_cache_read) +
        n(usage[:cache_write_5m]) * p(prices, :price_cache_write_5m) +
        n(usage[:cache_write_1h]) * p(prices, :price_cache_write_1h)

  defp output_part(usage, prices), do: n(usage[:output]) * p(prices, :price_output)

  @doc "Catalog prices (the entry's `data`) of `upstream_model` on provider `provider_id` in env snapshot `snap`."
  @spec prices(map(), String.t() | nil, String.t() | nil) :: map() | nil
  def prices(snap, provider_id, upstream_model) when is_binary(upstream_model) do
    with %{} = p <-
           Enum.find_value(snap.providers, fn {_, p} -> if p.id == provider_id, do: p end),
         %{data: data} <- Ket.AI.Catalog.entry(p, upstream_model, Map.get(snap, :overrides, %{})),
         do: data
  end

  def prices(_snap, _provider_id, _model), do: nil

  @doc """
  What a finished request costs: `%{provider: micros, cost: micros, insured: boolean}` for `usage` at `prices` and
  the request's final `status` (zero-completion insurance, see the moduledoc).
  """
  @spec charge(map() | nil, map() | nil, atom()) :: %{
          provider: non_neg_integer(),
          cost: non_neg_integer(),
          insured: boolean()
        }
  def charge(usage, prices, status) do
    provider = of(usage, prices)
    insured = status in @insured_statuses and n((usage || %{})[:output]) == 0
    %{provider: provider, cost: if(insured, do: 0, else: provider), insured: insured}
  end

  defp n(v) when is_integer(v) and v > 0, do: v
  defp n(_), do: 0

  defp p(nil, _k), do: 0

  defp p(prices, k) do
    case Map.get(prices, k) || Map.get(prices, Atom.to_string(k)) do
      v when is_integer(v) and v > 0 -> v
      _ -> 0
    end
  end
end
