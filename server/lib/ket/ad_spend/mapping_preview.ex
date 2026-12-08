defmodule Ket.AdSpend.MappingPreview do
  @moduledoc """
  The test-mapping preview (22 §9.6, `ad_spend_sources.test_mapping`): what a column map makes of a file or a
  table, without writing. From the rows `Ket.AdSpend.Files.read/3` or `Ket.AdSpend.Table.fetch/3` produced:

    * `rows_read`, `valid`, `rejected`;
    * `rows`: the first #{20} normalized rows (spend and conversion value in major units of their currency);
    * `errors`: per field, the count and up to 5 samples (`line`, `reason`); a field is named from the reason
      (`date …`, `spend …`, `no FX rate …` is `currency`, `campaign_id or campaign_name …` is `campaign_id`);
    * `date_range` (`from`, `to`), `currencies` found, `totals` (spend per currency, major units);
    * `blocking`: true while a required field (`date`, `spend`, `campaign_id`, `currency`) has errors, or the map
      cannot read the input at all (`error`); the source form refuses to save then.
  """
  alias Ket.AdSpend.{Files, Rows}

  @sample_rows 20
  @samples 5
  @required ~w(date spend campaign_id currency)
  # longest first, so `platform_conversion_value` wins over `platform`
  @named Files.fields() |> Enum.sort_by(&(-byte_size(&1)))

  @doc """
  The preview of `read` (`{:ok, rows, errors}` with file lines in `"_line"`, or `{:error, message}`) normalized
  with `defaults` and `fx` (`Ket.AdSpend.Rows.normalize/3`). `extra` is merged in (the input it came from).
  """
  @spec preview({:ok, [map()], [map()]} | {:error, String.t()}, map(), map(), map()) :: map()
  def preview(read, defaults, fx, extra \\ %{})

  def preview({:error, msg}, _defaults, _fx, extra) do
    Map.merge(
      %{
        rows_read: 0,
        valid: 0,
        rejected: 0,
        rows: [],
        errors: [],
        date_range: nil,
        currencies: [],
        totals: [],
        blocking: true,
        error: msg
      },
      extra
    )
  end

  def preview({:ok, rows, bad}, defaults, fx, extra) do
    {ok, rejected} = Rows.normalize(rows, defaults, fx)
    rejected = Enum.map(rejected, &%{line: Enum.at(rows, &1.index)["_line"], reason: &1.reason})
    errors = errors(bad ++ rejected)
    dates = Enum.map(ok, & &1.date)

    Map.merge(
      %{
        rows_read: length(rows) + length(bad),
        valid: length(rows) - length(rejected),
        rejected: length(bad) + length(rejected),
        rows: ok |> Enum.take(@sample_rows) |> Enum.map(&view/1),
        errors: errors,
        date_range:
          if(dates == [],
            do: nil,
            else: %{from: iso(Enum.min(dates, Date)), to: iso(Enum.max(dates, Date))}
          ),
        currencies: ok |> Enum.map(& &1.currency) |> Enum.uniq() |> Enum.sort(),
        totals: totals(ok),
        blocking: Enum.any?(errors, &(&1.field in @required)),
        error: nil
      },
      extra
    )
  end

  @doc "The field a rejection reason is about (`row` when none)."
  @spec field(String.t()) :: String.t()
  def field("no FX rate" <> _), do: "currency"
  def field("campaign_id or campaign_name" <> _), do: "campaign_id"
  def field(reason), do: Enum.find(@named, "row", &String.starts_with?(reason, &1))

  defp errors(list) do
    list
    |> Enum.group_by(&field(&1.reason))
    |> Enum.map(fn {f, es} ->
      %{field: f, count: length(es), samples: es |> Enum.take(@samples) |> Enum.map(&sample/1)}
    end)
    |> Enum.sort_by(&{-&1.count, &1.field})
  end

  defp sample(e), do: %{line: e[:line], reason: e.reason}

  defp totals(rows) do
    rows
    |> Enum.group_by(& &1.currency)
    |> Enum.map(fn {c, rs} ->
      %{currency: c, spend: major(Enum.sum(Enum.map(rs, & &1.spend_micros)))}
    end)
    |> Enum.sort_by(& &1.currency)
  end

  defp view(r) do
    %{
      date: iso(r.date),
      platform: r.platform,
      account_id: r.account_id,
      campaign_id: r.campaign_id,
      campaign_name: r.campaign_name,
      ad_group_id: r.ad_group_id,
      ad_group_name: r.ad_group_name,
      ad_id: r.ad_id,
      currency: r.currency,
      spend: major(r.spend_micros),
      spend_reporting: major(r.spend_reporting_micros),
      impressions: r.impressions,
      clicks: r.clicks,
      platform_conversions: r.platform_conversions,
      platform_conversion_value: major(r.platform_conversion_value_micros),
      utm_source: r.utm_source,
      utm_medium: r.utm_medium,
      utm_campaign: r.utm_campaign,
      utm_content: r.utm_content,
      utm_term: r.utm_term
    }
  end

  defp major(micros), do: micros / 1_000_000
  defp iso(d), do: Date.to_iso8601(d)
end
