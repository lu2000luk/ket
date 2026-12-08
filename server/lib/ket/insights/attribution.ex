defmodule Ket.Insights.Attribution do
  @moduledoc """
  Shapes the `Ket.Query.Attribution` statements (05 §13.2-§13.3):

      # attribution.report
      %{kind: "attribution", lookback_days: 30, half_life_days: 7, group_by: "channel", timezone: "UTC",
        totals: %{conversions: 12, revenue: 340.0}, truncated: %{conversions: 0, touchpoints: 0},
        models: %{"first_touch" => [%{channel: "Email", campaign: nil, source: nil, medium: nil,
                                      conversions: 5, revenue: 120.0, share: 0.4167}], ...}, meta: %{...}}

      # campaigns.report: one row per (UTM campaign, channel); conversions and revenue attributed by `model`
      %{kind: "campaigns", model: "last_non_direct", rows: [%{campaign: "spring", channel: "Email", visitors: 3,
        sessions: 4, bounce_rate: 0.25, converting_sessions: 1, conversion_rate: 0.25, conversions: 2,
        revenue: 80.0}], meta: %{...}}

      # landing_pages.report: one row per (entry page, channel)
      %{kind: "landing_pages", rows: [%{page: "/", channel: "Direct", visitors: 2, sessions: 2, bounce_rate: 0.5,
        converting_sessions: 1, conversion_rate: 0.5}], meta: %{...}}

  A touch's empty campaign, source or medium is `nil`. Rates and shares are nil without a denominator. Revenue is
  the sum of credit times the conversions' revenue property (no currency conversion). Conversions are the sum of
  credits: whole for the single-touch models, fractional for `linear`, `time_decay` and `position_based`.
  `truncated` counts the conversions and touchpoints over the per-user caps (22 §10.5).
  """
  alias Ket.Query.{Attribution, Result}

  @doc "The attribution report: rows per model grouped by `group_by`, top `limit` per model."
  def shape(:attribution, q, prep, opts, pairs) do
    %Result{rows: rows} = result(pairs, :attribution)
    models = Keyword.get(opts, :models, Attribution.models())
    group_by = Keyword.get(opts, :group_by, "channel")
    by_model = Enum.group_by(rows, &hd/1)

    out =
      Map.new(models, fn m ->
        grouped = group(Map.get(by_model, m, []), group_by)
        total = Enum.sum_by(grouped, & &1.conversions)

        {m,
         grouped
         |> Enum.map(&Map.put(&1, :share, rate(&1.conversions, total)))
         |> Enum.take(q.rows)}
      end)

    # every model credits each conversion once: any model's sum is the total
    any = Map.get(by_model, hd(Attribution.models()), [])

    %{
      kind: "attribution",
      timezone: prep.timezone,
      lookback_days: q.lookback,
      half_life_days: q.half_life,
      group_by: group_by,
      totals: %{
        conversions: whole(Enum.sum_by(any, &num(Enum.at(&1, 2)))),
        revenue: Enum.sum_by(any, &num(Enum.at(&1, 3)))
      },
      truncated: truncated(pairs),
      models: out,
      meta: meta(pairs)
    }
  end

  def shape(:campaigns, q, prep, opts, pairs) do
    model = Keyword.get(opts, :model, "last_non_direct")

    attributed =
      for [^model, touch, n, rev, _users] <- result(pairs, :attribution).rows,
          reduce: %{} do
        acc ->
          t = touch(touch)
          key = {t.campaign || "", t.channel}
          Map.update(acc, key, {num(n), num(rev)}, fn {a, r} -> {a + num(n), r + num(rev)} end)
      end

    rows =
      for [cmp, chan, vis, ses, bounces, convs] <- result(pairs, :campaign_sessions).rows do
        {n, rev} = Map.get(attributed, {cmp, chan}, {0, 0.0})

        cmp
        |> session_row(:campaign, chan, [vis, ses, bounces, convs])
        |> Map.merge(%{conversions: whole(n), revenue: rev})
      end

    %{
      kind: "campaigns",
      model: model,
      timezone: prep.timezone,
      lookback_days: q.lookback,
      half_life_days: q.half_life,
      truncated: truncated(pairs),
      rows: rows,
      meta: meta(pairs)
    }
  end

  def shape(:landing_pages, _q, prep, _opts, pairs) do
    rows =
      for [page, chan | nums] <- result(pairs, :landing_pages).rows,
          do: session_row(page, :page, chan, nums)

    %{kind: "landing_pages", timezone: prep.timezone, rows: rows, meta: meta(pairs)}
  end

  defp session_row(value, key, chan, [vis, ses, bounces, convs]) do
    %{
      key => blank(value),
      :channel => chan,
      :visitors => vis,
      :sessions => ses,
      :bounce_rate => rate(bounces, ses),
      :converting_sessions => convs,
      :conversion_rate => rate(convs, ses)
    }
  end

  defp truncated(pairs) do
    case result(pairs, :attribution_caps).rows do
      [[c, t]] -> %{conversions: int(c), touchpoints: int(t)}
      _ -> %{conversions: 0, touchpoints: 0}
    end
  end

  defp int(nil), do: 0
  defp int(n) when is_integer(n), do: n
  defp int(n) when is_binary(n), do: String.to_integer(n)
  defp int(n), do: trunc(n)

  defp result(pairs, kind) do
    {_, r} = Enum.find(pairs, fn {c, _} -> c.kind == kind end)
    r
  end

  @doc "A touch value `channel<TAB>campaign<TAB>source<TAB>medium` (or `Direct`) as a map."
  def touch(value) do
    [chan | rest] = String.split(value, "\t")
    [cmp, src, med] = rest |> Enum.concat(["", "", ""]) |> Enum.take(3)
    %{channel: chan, campaign: blank(cmp), source: blank(src), medium: blank(med)}
  end

  @keys %{
    "channel" => [:channel],
    "campaign" => [:campaign],
    "source" => [:source],
    "source_medium" => [:source, :medium],
    "channel_campaign" => [:channel, :campaign]
  }

  defp group(rows, group_by) do
    keys = Map.fetch!(@keys, group_by)

    rows
    |> Enum.reduce(%{}, fn [_m, touch, n, rev, _users], acc ->
      t = Map.take(touch(touch), keys)
      Map.update(acc, t, {num(n), num(rev)}, fn {a, r} -> {a + num(n), r + num(rev)} end)
    end)
    |> Enum.map(fn {t, {n, rev}} -> Map.merge(t, %{conversions: whole(n), revenue: rev}) end)
    |> Enum.sort_by(&{-&1.conversions, -&1.revenue, inspect(Map.take(&1, keys))})
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  # a whole credit sum (the single-touch models) as an integer
  defp whole(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp whole(n), do: n

  defp num(nil), do: 0.0
  defp num(n) when is_number(n), do: n / 1

  defp rate(_n, 0), do: nil
  defp rate(n, d), do: n / d

  defp meta(pairs) do
    metas = Enum.map(pairs, fn {_, %Result{meta: m}} -> m end)

    %{
      query_ms: metas |> Enum.map(&Map.get(&1, :query_ms, 0)) |> Enum.max(),
      rows_read: Enum.sum_by(metas, &Map.get(&1, :rows_read, 0)),
      bytes_read: Enum.sum_by(metas, &Map.get(&1, :bytes_read, 0)),
      cached: false
    }
  end
end
