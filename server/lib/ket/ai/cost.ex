defmodule Ket.AI.Cost do
  @moduledoc """
  Request cost from prices × normalized usage (04 §6.1, §8.5). Prices are integer **micro-USD per million tokens**
  (`price_input`, `price_output`, `price_cache_read`, `price_cache_write_5m`, `price_cache_write_1h`,
  `price_cache_write_30m`, `price_cache_write_12h`) plus `price_request` (micro-USD per request) and, for realtime
  audio (`audio_seconds_in/out` in the usage, #169), `price_audio_second_in/out` (micro-USD per second). Both terms add
  up, so a realtime model whose provider reports audio inside its token counts (OpenAI Realtime, Gemini Live) is
  priced by tokens or by seconds, never both.

  `compute/3` gives `cost_micros` (OpenRouter's own `usage.cost` when the upstream reported one, it is authoritative),
  `uncached_cost_micros` (every prompt token at `price_input`) and `cache_savings_micros = uncached − cost`
  (negative when cache writes cost more than reads saved). Unknown prices (or an entry without
  `price_input` and `price_output`) give nil fields; a nonzero cost is at least 1 micro.

  A missing cache price falls back: read and the 5 min / 30 min / 12 h writes to `price_input`, the 1 h write to the
  5 min one.

  As built (Milestone D, #77): prices come from the provider's `settings.prices` (`{"<upstream model>" | "*":
  {price_*: int}}`) via `prices/2`. shortcut: the model catalog (#75) adds catalog prices under these overrides.

  `charge/4` (04 §25.4) is what a finished request costs the env: `provider` (what the provider charges), `cost`
  (what budgets and spend count) and `insured`. **Zero-completion insurance**: a completion that ended with no output
  tokens and a provider error or an empty response (`status` `:ok`, `:error` or `:upstream_error`) is insured:
  `cost` 0, `provider` still recorded. A client abort is never insured. `breakdown/3` splits the computed cost into
  prompt and completion parts and the cache discount (#165).
  """

  @insured_statuses [:ok, :error, :upstream_error]
  # only completions can be empty: embeddings, rerank, speech and transcripts never have output tokens
  @completion_formats [:oa_chat, :oa_resp, :an_msg, :gm_gen, :gm_int]

  @fields ~w(price_input price_output price_cache_read price_cache_write_5m price_cache_write_1h
    price_cache_write_30m price_cache_write_12h price_request price_audio_second_in price_audio_second_out)

  @type prices :: %{optional(String.t()) => non_neg_integer()}
  @type t :: %{
          cost_micros: integer() | nil,
          uncached_cost_micros: integer() | nil,
          cache_savings_micros: integer() | nil
        }

  @doc "The price fields."
  def fields, do: @fields

  @doc "The prices of `upstream_model` on `provider` (its `settings.prices` entry, else `\"*\"`), or nil."
  @spec prices(map(), String.t()) :: prices() | nil
  def prices(%{settings: %{"prices" => %{} = table}}, model),
    do: table[model] || table["*"]

  def prices(_provider, _model), do: nil

  @doc """
  The cost of `usage` (`Ket.AI.Usage.t()`) at `prices`. `format` is the response format: Gemini reports thinking
  tokens beside the output, so they are billed as output there.
  """
  @spec compute(map() | nil, prices() | nil, atom()) :: t()
  def compute(nil, _prices, _format),
    do: %{cost_micros: nil, uncached_cost_micros: nil, cache_savings_micros: nil}

  def compute(u, prices, format) do
    upstream = u[:upstream_cost_micros]

    {cost, uncached} =
      case prices do
        # a partial entry without input or output prices gives no made-up cost
        %{"price_input" => i, "price_output" => o} = p when is_integer(i) and is_integer(o) ->
          {round_m(actual(u, p, format)), round_m(uncached(u, p, format))}

        _ ->
          {nil, nil}
      end

    cost = upstream || cost

    %{
      cost_micros: cost,
      uncached_cost_micros: uncached,
      cache_savings_micros: diff(uncached, cost)
    }
  end

  @doc """
  The recorded cost of `usage` (04 §10.1, what the spend counters and `ai_requests` get): `compute/3`'s
  `cost_micros` (the provider-reported cost first), 0 without usage or prices.
  """
  @spec of(map() | nil, prices() | nil, atom()) :: non_neg_integer()
  def of(usage, prices, format), do: max(compute(usage, prices, format).cost_micros || 0, 0)

  @doc """
  What a finished request costs: `%{provider: micros, cost: micros, insured: boolean}` for `usage` at `prices` and
  the request's final `status` (zero-completion insurance, see the moduledoc).
  """
  @spec charge(map() | nil, prices() | nil, atom(), atom()) :: %{
          provider: non_neg_integer(),
          cost: non_neg_integer(),
          insured: boolean()
        }
  def charge(usage, prices, format, status) do
    provider = of(usage, prices, format)

    insured =
      status in @insured_statuses and format in @completion_formats and
        out_tokens(usage, format) == 0

    %{provider: provider, cost: if(insured, do: 0, else: provider), insured: insured}
  end

  # Gemini thoughts are output: a thinking-only response is not an empty completion
  defp out_tokens(%{} = u, :gm_gen), do: tok(u[:output]) + tok(u[:reasoning])
  defp out_tokens(%{} = u, _format), do: tok(u[:output])
  defp out_tokens(_, _format), do: 0

  defp tok(n) when is_integer(n) and n > 0, do: n
  defp tok(_), do: 0

  @doc """
  The prompt and completion parts of the recorded cost (`of/3`, provider-reported cost included) in micro-USD (the
  request price and audio in the prompt part) and the cache discount: what the cache reads saved against the
  uncached input price. The parts split the cost by the priced shares (by token counts without a priced entry), so
  they sum to it. Zeros without usage.
  """
  @spec breakdown(map() | nil, prices() | nil, atom()) :: %{
          prompt: non_neg_integer(),
          completion: non_neg_integer(),
          cache_discount: non_neg_integer()
        }
  def breakdown(%{} = u, prices, format) do
    total = of(u, prices, format)
    {inp, out, saved} = shares(u, prices, format)
    prompt = if inp + out == 0, do: total, else: div(2 * total * inp + inp + out, 2 * (inp + out))
    %{prompt: prompt, completion: total - prompt, cache_discount: div(saved + 500_000, 1_000_000)}
  end

  def breakdown(_usage, _prices, _format), do: %{prompt: 0, completion: 0, cache_discount: 0}

  defp shares(u, %{"price_input" => i, "price_output" => o} = p, format)
       when is_integer(i) and is_integer(o) do
    out = output(u, p, format)

    saved =
      u.cache_read *
        max(price(p, "price_input") - price(p, "price_cache_read", price(p, "price_input")), 0)

    case {actual(u, p, format) - out, out} do
      {0, 0} -> token_shares(u, format, saved)
      {inp, out} -> {inp, out, saved}
    end
  end

  defp shares(u, _prices, format), do: token_shares(u, format, 0)

  defp token_shares(u, format, saved),
    do: {tok(u[:input]) + tok(u[:cache_read]), out_tokens(u, format), saved}

  defp diff(a, b) when is_integer(a) and is_integer(b), do: a - b
  defp diff(_, _), do: nil

  # numerators in micro-USD × 1e6, divided once to keep rounding to one step
  defp actual(u, p, format) do
    input = price(p, "price_input")
    w5 = price(p, "price_cache_write_5m", input)

    u.input * input + u.cache_read * price(p, "price_cache_read", input) +
      u.cache_write_5m * w5 +
      Map.get(u, :cache_write_1h, 0) * price(p, "price_cache_write_1h", w5) +
      Map.get(u, :cache_write_30m, 0) * price(p, "price_cache_write_30m", input) +
      Map.get(u, :cache_write_12h, 0) * price(p, "price_cache_write_12h", input) +
      output(u, p, format) + audio(u, p) + price(p, "price_request") * 1_000_000
  end

  defp uncached(u, p, format) do
    prompt =
      u.input + u.cache_read + u.cache_write_5m + Map.get(u, :cache_write_1h, 0) +
        Map.get(u, :cache_write_30m, 0) + Map.get(u, :cache_write_12h, 0)

    prompt * price(p, "price_input") + output(u, p, format) + audio(u, p) +
      price(p, "price_request") * 1_000_000
  end

  # realtime audio seconds (floats) at micro-USD per second, scaled like the token numerators
  defp audio(u, p) do
    round(
      (secs(u[:audio_seconds_in]) * price(p, "price_audio_second_in") +
         secs(u[:audio_seconds_out]) * price(p, "price_audio_second_out")) * 1_000_000
    )
  end

  defp secs(s) when is_number(s) and s > 0, do: s
  defp secs(_), do: 0

  defp output(u, p, :gm_gen), do: (u.output + u.reasoning) * price(p, "price_output")
  defp output(u, p, _format), do: u.output * price(p, "price_output")

  defp price(p, k, default \\ 0) do
    case p[k] do
      n when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end

  # a nonzero cost never rounds to 0, so sums over many tiny requests do not lose spend
  defp round_m(0), do: 0
  defp round_m(n), do: max(div(n + 500_000, 1_000_000), 1)

  @doc "Changeset errors of a `settings.prices` value (a provider row setting)."
  @spec price_errors(atom(), term()) :: [{atom(), String.t()}]
  def price_errors(field, table) when is_map(table) and map_size(table) <= 1000 do
    ok =
      Enum.all?(table, fn {model, p} ->
        is_binary(model) and byte_size(model) in 1..512 and is_map(p) and
          Enum.all?(p, fn {k, v} -> k in @fields and is_integer(v) and v >= 0 end)
      end)

    if ok,
      do: [],
      else: [
        {field,
         "prices: an object of up to 1000 models (or \"*\"), each {price_*: non-negative integer micro-USD}"}
      ]
  end

  def price_errors(field, _), do: [{field, "prices: must be an object of at most 1000 models"}]
end
