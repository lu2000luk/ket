defmodule Ket.Revenue.Money do
  @moduledoc """
  Amounts, currencies and billing periods of `Ket.Revenue`.

    * Amounts are integer micros (1 unit = 1_000_000). Stripe minor units use ISO 4217 exponents (`JPY` 0,
      `KWD` 3, else 2); App Store prices are milliunits; Play prices are `units` + `nanos` or `priceMicros`.
    * MRR normalizes a recurring price to 30.4375 days: `month` ×1, `year` ÷12, `week` ×52/12, `day` ×365/12,
      each divided by the interval count (a quarterly price is ÷3).
    * FX: `rate/2` is how many reporting-currency units one unit of `currency` is worth: the env's `fx_rates`
      entry, else the built-in approximate USD table (`default_usd/0`, cross rates through USD), else nil.
  """

  # Stripe sends ISK, HUF and TWD with two decimals, so only its zero-decimal list is here
  @zero ~w(BIF CLP DJF GNF JPY KMF KRW MGA PYG RWF UGX VND VUV XAF XOF XPF)
  @three ~w(BHD JOD KWD OMR TND IQD LYD)

  # approximate value of one unit in USD (late 2026); the per-env table overrides it (Op revenue_settings.update)
  @usd %{
    "USD" => 1.0,
    "EUR" => 1.16,
    "GBP" => 1.33,
    "JPY" => 0.0066,
    "CNY" => 0.14,
    "CAD" => 0.72,
    "AUD" => 0.66,
    "NZD" => 0.57,
    "CHF" => 1.25,
    "SEK" => 0.105,
    "NOK" => 0.099,
    "DKK" => 0.155,
    "ISK" => 0.0079,
    "PLN" => 0.27,
    "CZK" => 0.048,
    "HUF" => 0.003,
    "RON" => 0.23,
    "BGN" => 0.59,
    "TRY" => 0.024,
    "UAH" => 0.024,
    "INR" => 0.0113,
    "PKR" => 0.0035,
    "BDT" => 0.0082,
    "IDR" => 0.00006,
    "KRW" => 0.00069,
    "SGD" => 0.77,
    "HKD" => 0.128,
    "TWD" => 0.032,
    "THB" => 0.031,
    "MYR" => 0.24,
    "PHP" => 0.017,
    "VND" => 0.000038,
    "KZT" => 0.0019,
    "BRL" => 0.19,
    "MXN" => 0.054,
    "ARS" => 0.0007,
    "CLP" => 0.00106,
    "COP" => 0.00026,
    "PEN" => 0.29,
    "ZAR" => 0.057,
    "NGN" => 0.00068,
    "EGP" => 0.021,
    "MAD" => 0.108,
    "KES" => 0.0077,
    "AED" => 0.2723,
    "SAR" => 0.2667,
    "QAR" => 0.2747,
    "KWD" => 3.26,
    "BHD" => 2.65,
    "OMR" => 2.6,
    "JOD" => 1.41,
    "ILS" => 0.3
  }

  @doc "The built-in approximate USD value of one unit per currency."
  def default_usd, do: @usd

  @doc "ISO 4217 minor-unit exponent."
  @spec exponent(String.t()) :: 0 | 2 | 3
  def exponent(c) when c in @zero, do: 0
  def exponent(c) when c in @three, do: 3
  def exponent(_), do: 2

  @doc "Micros of an amount in minor units (Stripe)."
  @spec from_minor(integer(), String.t()) :: integer()
  def from_minor(amount, currency) when is_integer(amount),
    do: amount * Integer.pow(10, 6 - exponent(String.upcase(currency)))

  def from_minor(_amount, _currency), do: 0

  @doc "Micros of a Google `Money` (`units` as a string or integer, `nanos`)."
  @spec from_units(term(), term()) :: integer()
  def from_units(units, nanos) do
    u =
      case units do
        n when is_integer(n) -> n
        s when is_binary(s) -> String.to_integer(s)
        _ -> 0
      end

    u * 1_000_000 + div(if(is_integer(nanos), do: nanos, else: 0), 1000)
  rescue
    ArgumentError -> 0
  end

  @doc "The monthly (MRR) value of a recurring price, rounded to whole micros; 0 for a one-time price."
  @spec monthly(integer(), String.t(), pos_integer()) :: integer()
  def monthly(micros, interval, count \\ 1)

  def monthly(micros, _interval, count) when not is_integer(count) or count < 1,
    do: monthly(micros, "month", 1)

  def monthly(micros, "month", count), do: div(micros, count)
  def monthly(micros, "year", count), do: div(micros, 12 * count)
  def monthly(micros, "week", count), do: div(micros * 52, 12 * count)
  def monthly(micros, "day", count), do: div(micros * 365, 12 * count)
  def monthly(_micros, _interval, _count), do: 0

  @doc ~s|An ISO 8601 period (`P1M`, `P3M`, `P1Y`, `P1W`, `P7D`) as `{interval, count}`; nil when invalid.|
  @spec period(term()) :: {String.t(), pos_integer()} | nil
  def period("P" <> rest) do
    case Integer.parse(rest) do
      {n, "D"} when n > 0 -> if rem(n, 7) == 0, do: {"week", div(n, 7)}, else: {"day", n}
      {n, "W"} when n > 0 -> {"week", n}
      {n, "M"} when n > 0 -> {"month", n}
      {n, "Y"} when n > 0 -> {"year", n}
      _ -> nil
    end
  end

  def period(_), do: nil

  @doc """
  The billing period a paid span (`from_ms` .. `to_ms`) most likely is: about 1/2/3/6 months, 1 year, 1 week or
  N days. nil when the span is not positive.
  """
  @spans [
    {360..370, {"year", 1}},
    {175..190, {"month", 6}},
    {85..95, {"month", 3}},
    {56..64, {"month", 2}},
    {27..32, {"month", 1}},
    {14..14, {"week", 2}},
    {7..7, {"week", 1}}
  ]
  @spec infer_period(integer() | nil, integer() | nil) :: {String.t(), pos_integer()} | nil
  def infer_period(from_ms, to_ms)
      when is_integer(from_ms) and is_integer(to_ms) and to_ms > from_ms do
    days = max(round((to_ms - from_ms) / 86_400_000), 1)
    Enum.find_value(@spans, {"day", days}, fn {range, p} -> if days in range, do: p end)
  end

  def infer_period(_, _), do: nil

  @doc "Units of `reporting` one unit of `currency` is worth under `fx_rates`, or nil when unknown."
  @spec rate(map(), String.t(), String.t()) :: float() | nil
  def rate(_fx_rates, same, same), do: 1.0

  def rate(fx_rates, currency, reporting) do
    case fx_rates[currency] do
      r when is_number(r) ->
        r * 1.0

      nil ->
        with c when is_number(c) <- @usd[currency],
             r when is_number(r) <- @usd[reporting],
             do: c / r
    end
  end

  @doc "`micros` of `currency` in `reporting`, or `:missing` when no rate is known."
  @spec convert(integer(), String.t(), String.t(), map()) :: {:ok, integer()} | :missing
  def convert(0, _currency, _reporting, _fx), do: {:ok, 0}

  def convert(micros, currency, reporting, fx) do
    case rate(fx, currency, reporting) do
      nil -> :missing
      r -> {:ok, round(micros * r)}
    end
  end
end
