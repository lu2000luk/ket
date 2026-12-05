defmodule Ket.AdSpend.Rows do
  @moduledoc """
  Normalizes spend rows (22 §9.3–§9.5) from any source into the `ad_spend` shape: string-keyed input maps (the Op
  and script field names, `spend` and `platform_conversion_value` in major units of `currency`; API kinds send
  `spend_micros` and `platform_conversion_value_micros` instead) become atom-keyed rows with both the account
  currency micros and the env reporting currency micros (`Ket.Revenue` FX table at import). A row without a date,
  a numeric spend, a currency or a campaign id or name is rejected with its index and reason; so is a currency the
  FX table cannot convert. A key column with only a name gets `name:<name>` as its id, so rows of distinct names
  never collapse. Rows of equal key in one write are summed.
  """
  alias Ket.Revenue.Money

  @max_str 512
  @text ~w(account_id campaign_name ad_group_name utm_source utm_medium utm_campaign utm_content utm_term)a
  @sums ~w(spend_micros spend_reporting_micros impressions clicks platform_conversions
    platform_conversion_value_micros platform_conversion_value_reporting_micros)a

  @type row :: %{atom() => term()}

  @doc """
  `{rows, rejected}` for `input` (string-keyed maps). `defaults`: `platform`, `currency` (used when a row has
  none), `level` (ids below it are cleared). `fx`: `%{reporting: "USD", rates: %{...}}`.
  """
  @spec normalize([map()], map(), map()) ::
          {[row()], [%{index: non_neg_integer(), reason: String.t()}]}
  def normalize(input, defaults, fx) do
    {rows, rejected} =
      input
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {r, i}, {ok, bad} ->
        case row(r, defaults, fx) do
          {:ok, row} -> {[row | ok], bad}
          {:error, why} -> {ok, [%{index: i, reason: why} | bad]}
        end
      end)

    {rows |> Enum.reverse() |> merge(), Enum.reverse(rejected)}
  end

  @doc "Sums rows of equal key (date, campaign, ad group, ad)."
  @spec merge([row()]) :: [row()]
  def merge(rows) do
    rows
    |> Enum.group_by(&key/1)
    |> Enum.map(fn {_k, [first | _] = group} ->
      Enum.reduce(@sums, first, fn f, acc ->
        Map.put(acc, f, group |> Enum.map(&Map.fetch!(&1, f)) |> Enum.sum())
      end)
    end)
    |> Enum.sort_by(&{Date.to_iso8601(&1.date), &1.campaign_id, &1.ad_group_id, &1.ad_id})
  end

  @doc "The replace key of a row."
  def key(r), do: {r.date, r.campaign_id, r.ad_group_id, r.ad_id}

  @doc "The FX settings of an environment (`Ket.Revenue.settings/1`)."
  @spec fx(String.t()) :: map()
  def fx(env_id) do
    s = Ket.Revenue.settings(env_id)
    %{reporting: s.reporting_currency || "USD", rates: s.fx_rates || %{}}
  end

  @doc "Converts `micros` of `currency` to the reporting currency: `{:ok, n}` or `:missing`."
  @spec convert(integer(), String.t(), map()) :: {:ok, integer()} | :missing
  def convert(micros, currency, fx), do: Money.convert(micros, currency, fx.reporting, fx.rates)

  defp row(r, defaults, fx) when is_map(r) do
    with {:ok, date} <- date(r["date"]),
         {:ok, spend} <- money(r, "spend"),
         {:ok, value} <- money(r, "platform_conversion_value"),
         {:ok, currency} <- currency(r["currency"] || defaults[:currency]),
         {:ok, ids} <- ids(r, defaults[:level] || "ad"),
         {:ok, spend_rep} <- fx(spend, currency, fx),
         {:ok, value_rep} <- fx(value, currency, fx) do
      text = Map.new(@text, &{&1, str(r[Atom.to_string(&1)])})

      {:ok,
       text
       |> Map.merge(ids)
       |> Map.merge(%{
         date: date,
         platform: str(r["platform"]) |> blank(str(defaults[:platform])),
         currency: currency,
         spend_micros: spend,
         spend_reporting_micros: spend_rep,
         impressions: count(r["impressions"]),
         clicks: count(r["clicks"]),
         platform_conversions: float(r["platform_conversions"]),
         platform_conversion_value_micros: value,
         platform_conversion_value_reporting_micros: value_rep
       })}
    end
  end

  defp row(_r, _defaults, _fx), do: {:error, "not an object"}

  defp blank("", default), do: default
  defp blank(v, _default), do: v

  defp date(%Date{} = d), do: {:ok, d}

  defp date(s) when is_binary(s) do
    case Date.from_iso8601(String.trim(s)) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, "date must be YYYY-MM-DD"}
    end
  end

  defp date(_), do: {:error, "date is required"}

  # `<field>_micros` (an integer) wins over `<field>` (major units); spend is required, the value is not
  defp money(r, field) do
    case {r[field <> "_micros"], r[field]} do
      {m, _} when is_integer(m) -> {:ok, m}
      {_, v} when is_number(v) -> {:ok, round(v * 1_000_000)}
      {_, v} when is_binary(v) -> decimal(v, field)
      {nil, nil} when field == "spend" -> {:error, "spend is required"}
      {nil, nil} -> {:ok, 0}
      _ -> {:error, "#{field} must be a number"}
    end
  end

  defp decimal(v, field) do
    case Decimal.parse(String.trim(v)) do
      {d, ""} -> {:ok, d |> Decimal.mult(1_000_000) |> Decimal.round(0) |> Decimal.to_integer()}
      _ -> {:error, "#{field} must be a number"}
    end
  end

  defp currency(c) when is_binary(c) do
    c = c |> String.trim() |> String.upcase()
    if c =~ ~r/\A[A-Z]{3}\z/, do: {:ok, c}, else: {:error, "currency must be an ISO 4217 code"}
  end

  defp currency(_), do: {:error, "currency is required (in the row or on the source)"}

  defp fx(micros, currency, fx) do
    case convert(micros, currency, fx) do
      {:ok, n} -> {:ok, n}
      :missing -> {:error, "no FX rate from #{currency} to #{fx.reporting}"}
    end
  end

  @levels %{"campaign" => 1, "ad_group" => 2, "ad" => 3}

  defp ids(r, level) do
    depth = @levels[level] || 3
    campaign = id(r["campaign_id"], r["campaign_name"])

    if campaign == "" do
      {:error, "campaign_id or campaign_name is required"}
    else
      {:ok,
       %{
         campaign_id: campaign,
         ad_group_id: if(depth >= 2, do: id(r["ad_group_id"], r["ad_group_name"]), else: ""),
         ad_id: if(depth >= 3, do: id(r["ad_id"], nil), else: "")
       }}
    end
  end

  defp id(id, name) do
    case {str(id), str(name)} do
      {"", ""} -> ""
      {"", n} -> "name:" <> n
      {i, _} -> i
    end
  end

  defp str(nil), do: ""
  defp str(v) when is_binary(v), do: v |> String.trim() |> String.slice(0, @max_str)
  defp str(v) when is_integer(v), do: Integer.to_string(v)
  defp str(v) when is_float(v), do: v |> round() |> Integer.to_string()
  defp str(_), do: ""

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(f) when is_float(f) and f >= 0, do: round(f)

  defp count(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  defp count(_), do: 0

  defp float(n) when is_number(n), do: n * 1.0

  defp float(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp float(_), do: 0.0
end
