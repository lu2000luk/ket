defmodule Ket.Insights.Web do
  @moduledoc """
  Shapes the web analytics statements (`Ket.Query.Web`) into the response:

      %{kind: "web", interval: "day", timezone: "Europe/Rome",
        overview: %{visitors: 7, pageviews: 13, sessions: 7, bounce_rate: 0.2857 | nil,
                    avg_session_duration: 324.1 | nil,          # seconds; nil without sessions
                    goals: [%{name: "Signup", visitors: 2, conversions: 3, conversion_rate: 0.28}]},  # with goals
        series: [%{bucket: "2026-03-10T00:00:00+01:00", ts: 1773097200, visitors: 5, pageviews: 8, sessions: 5}],
        tables: %{pages: [%{value: "/", visitors: 5, pageviews: 5}],
                  entry_pages: [%{value: "/", visitors: 3, sessions: 3, bounce_rate: 0.333,
                                  conversions: 1, conversion_rate: 0.333}],   # conversions with goals
                  regions: [%{value: "Lombardy", country: "IT", visitors: 1, ...}], ...,
                  outbound_links: [%{value: "https://x.com/a", visitors: 1, clicks: 2}],
                  not_found_pages: [%{value: "/old", visitors: 1, pageviews: 1}]},
        vitals: %{samples: 4, lcp: %{p50, p75, p90, p99, samples, good, needs_improvement, poor, rating}, inp: ...,
                  pages: [%{value: "/", samples: 2, lcp: 1800.0, inp: ..., cls: ..., fcp: ..., ttfb: ...}]},  # p75s
        engagement: %{pageleaves: 5, avg_scroll_pct: 62.5, deep_scroll_rate: 0.4, avg_time_on_page: 31.2,
                      pages: [%{value: "/", pageleaves: 2, ...}]},
        compare: nil | %{overview: ..., series: ..., tables: ..., vitals: ..., engagement: ...},  # previous period
        meta: %{query_ms, rows_read, bytes_read, plans, rollup: "web_hourly" | nil, sampled: nil, cached, computed_at}}

  Series visitors are per bucket (not additive). An empty value in a table is the empty string (direct traffic,
  unknown device, ...). `tables` has every key of `Ket.Query.Web.dims/0` plus `pages`, `outbound_links` and
  `not_found_pages`. Rates, shares and averages are nil without a denominator. A vitals rating is the p75's:
  `good`, `needs_improvement` or `poor`.

  With `sections` (#284, a dashboard tile asks for what it draws) only those parts are computed: `overview`
  (`%{}`), `series` (`[]`) and `tables` (only the requested tables) stay keys, `vitals` and `engagement` are left
  out when not asked for.
  """
  alias Ket.Query.Result
  alias Ket.Query.Web

  def shape(q, prep, pairs) do
    by = Map.new(pairs, fn {c, r} -> {{c.kind, c.period}, r} end)
    plans = pairs |> Enum.flat_map(fn {c, _} -> c.plans end) |> Enum.uniq()

    Map.merge(
      %{
        kind: "web",
        interval: prep.interval,
        timezone: prep.timezone,
        compare: if(q.compare, do: period(q, by, :previous)),
        meta: meta(pairs, plans)
      },
      period(q, by, :current)
    )
  end

  @doc """
  The shaped answer of an aggregate-only source: without the tables it does not have (`names`), and without the goal
  conversions of its other tables, which it does not report.
  """
  def without(shaped, names) do
    gone = Enum.map(names, &String.to_existing_atom/1)

    shaped |> trim(gone) |> Map.update!(:compare, &(&1 && trim(&1, gone)))
  end

  defp trim(part, gone) do
    tables =
      for {k, rows} <- part.tables,
          k not in gone,
          into: %{},
          do: {k, Enum.map(rows, &Map.drop(&1, [:conversions, :conversion_rate]))}

    %{part | tables: tables}
  end

  # a part whose statement did not run (`sections`) is left out; overview, series and tables are always keys
  defp period(q, by, p) do
    r = &Map.get(by, {&1, p})
    overview = if res = r.(:web_overview), do: overview(res), else: %{}

    overview =
      if r.(:web_goals), do: Map.put(overview, :goals, goals(q, r, overview)), else: overview

    %{
      overview: overview,
      series: if(res = r.(:web_series), do: series(res), else: []),
      tables: tables(q, r)
    }
    |> put_part(:vitals, r.(:web_vitals), &vitals/1)
    |> put_part(:engagement, r.(:web_engagement), &engagement/1)
  end

  defp put_part(map, _key, nil, _fun), do: map
  defp put_part(map, key, res, fun), do: Map.put(map, key, fun.(res))

  defp overview(%Result{rows: [[pvs, vis, ses, bounces, avg]]}) do
    %{
      visitors: vis,
      pageviews: pvs,
      sessions: ses,
      bounce_rate: rate(bounces, ses),
      avg_session_duration: if(ses > 0, do: avg)
    }
  end

  defp goals(q, r, overview) do
    %Result{rows: [row]} = r.(:web_goals)

    for {g, [vis, n]} <- Enum.zip(q.goals, Enum.chunk_every(row, 2)),
        do: %{
          name: g.name,
          visitors: vis,
          conversions: n,
          conversion_rate: rate(vis, overview.visitors)
        }
  end

  defp series(%Result{rows: rows}) do
    for [ts, bucket, pvs, vis, ses] <- rows,
        do: %{bucket: iso(bucket), ts: ts, visitors: vis, pageviews: pvs, sessions: ses}
  end

  defp tables(q, r) do
    %{}
    |> Map.merge(if res = r.(:web_tables), do: dim_tables(q, res), else: %{})
    |> put_part(:pages, r.(:web_pages), &page_rows/1)
    |> put_part(:outbound_links, r.(:web_outbound), fn res ->
      for [v, vis, n] <- res.rows, do: %{value: v, visitors: vis, clicks: n}
    end)
    |> put_part(:not_found_pages, r.(:web_not_found), &page_rows/1)
  end

  # d is from the closed compile-time Web.dims() list
  # sobelow_skip ["DOS.StringToAtom"]
  defp dim_tables(q, %Result{rows: rows}) do
    by_dim = Enum.group_by(rows, &hd/1)

    Map.new(Web.dims(), fn d ->
      {String.to_atom(d), for(row <- Map.get(by_dim, d, []), do: dim_row(d, row, q.goals != []))}
    end)
  end

  defp page_rows(%Result{rows: rows}),
    do: for([v, vis, pvs] <- rows, do: %{value: v, visitors: vis, pageviews: pvs})

  defp dim_row(d, [_, value, vis, ses, bounces, convs], goals?) do
    row = %{value: value, visitors: vis, sessions: ses, bounce_rate: rate(bounces, ses)}

    row =
      if d in Web.country_dims() do
        [country, name] = String.split(value, "\t", parts: 2)
        %{row | value: name} |> Map.put(:country, country)
      else
        row
      end

    if goals?,
      do: Map.merge(row, %{conversions: convs, conversion_rate: rate(convs, ses)}),
      else: row
  end

  # m is from the closed compile-time Web.vitals() list
  # sobelow_skip ["DOS.StringToAtom"]
  defp vitals(%Result{rows: rows}) do
    {[[_, _, n | all]], pages} = Enum.split_with(rows, &(hd(&1) == 1))
    metrics = Enum.zip(Web.vitals(), Enum.chunk_every(all, 4))

    overall =
      Map.new(metrics, fn {{m, good_max, poor_min}, [qs, cnt, good, poor]} ->
        p75 = Enum.at(qs, 1)

        {String.to_atom(m),
         %{
           p50: Enum.at(qs, 0),
           p75: p75,
           p90: Enum.at(qs, 2),
           p99: Enum.at(qs, 3),
           samples: cnt,
           good: rate(good, cnt),
           needs_improvement: rate(cnt - good - poor, cnt),
           poor: rate(poor, cnt),
           rating: rating(cnt, p75, good_max, poor_min)
         }}
      end)

    page_rows =
      for [_, value, pn | aggs] <- pages do
        p75s =
          Map.new(Enum.zip(Web.vitals(), Enum.chunk_every(aggs, 4)), fn {{m, _, _}, [qs, cnt | _]} ->
            {String.to_atom(m), if(cnt > 0, do: Enum.at(qs, 1))}
          end)

        Map.merge(p75s, %{value: value, samples: pn})
      end

    Map.merge(overall, %{samples: n, pages: page_rows})
  end

  defp rating(0, _, _, _), do: nil
  defp rating(_, nil, _, _), do: nil
  defp rating(_, p75, good, _) when p75 <= good, do: "good"
  defp rating(_, p75, _, poor) when p75 > poor, do: "poor"
  defp rating(_, _, _, _), do: "needs_improvement"

  defp engagement(%Result{rows: rows}) do
    {[overall], pages} = Enum.split_with(rows, &(hd(&1) == 1))

    row = fn [_, value, n, avg, deep, cnt, dur] ->
      %{
        value: value,
        pageleaves: n,
        avg_scroll_pct: avg,
        deep_scroll_rate: rate(deep, cnt),
        avg_time_on_page: dur
      }
    end

    overall |> row.() |> Map.delete(:value) |> Map.put(:pages, Enum.map(pages, row))
  end

  defp rate(_, 0), do: nil
  defp rate(n, d), do: n / d

  defp iso(bucket), do: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, bucket, "\\1:\\2")

  defp meta(pairs, plans) do
    metas = Enum.map(pairs, fn {_, %Result{meta: m}} -> m end)
    sum = fn k -> metas |> Enum.map(&Map.get(&1, k, 0)) |> Enum.sum() end

    %{
      query_ms: metas |> Enum.map(&Map.get(&1, :query_ms, 0)) |> Enum.max(),
      rows_read: sum.(:rows_read),
      bytes_read: sum.(:bytes_read),
      plans: plans,
      rollup: if(:rollup in plans, do: "web_hourly"),
      sampled: nil,
      cached: false
    }
  end

  @doc """
  Realtime: `%{minutes: 5, visitors: 3, sessions: 2, pageviews: 4, pages: [%{value, visitors, pageviews}],
  referrers: [...], countries: [...], meta: %{...}}`.
  """
  # d is from a literal list
  # sobelow_skip ["DOS.StringToAtom"]
  def shape_live(minutes, pairs) do
    by = Map.new(pairs, fn {c, r} -> {c.kind, r} end)
    %Result{rows: [[vis, ses, pvs]]} = by.web_live
    by_dim = Enum.group_by(by.web_live_tables.rows, &hd/1)

    tables =
      Map.new(~w(pages referrers countries), fn d ->
        {String.to_atom(d),
         for(
           [_, v, vis, n] <- Map.get(by_dim, d, []),
           do: %{value: v, visitors: vis, pageviews: n}
         )}
      end)

    Map.merge(tables, %{
      minutes: minutes,
      visitors: vis,
      sessions: ses,
      pageviews: pvs,
      meta: meta(pairs, [:raw])
    })
  end

  @doc """
  Release adoption: `%{kind: "release_adoption", interval, timezone, versions: ["2.1.0", ..., "$other"],
  buckets: [%{bucket, ts, users: 10, versions: [%{version: "2.1.0", users: 7, share: 0.7}]}], meta}`; `users` is the
  bucket's active users with a version, and buckets without any are absent.
  """
  def shape_releases(prep, [{c, %Result{rows: rows}} = pair]) do
    buckets =
      rows
      |> Enum.chunk_by(fn [ts | _] -> ts end)
      |> Enum.map(fn [[ts, bucket | _] | _] = rs ->
        total = rs |> Enum.map(&List.last/1) |> Enum.sum()

        %{
          bucket: iso(bucket),
          ts: ts,
          users: total,
          versions: for([_, _, v, n] <- rs, do: %{version: v, users: n, share: n / total})
        }
      end)

    totals =
      rows
      |> Enum.group_by(&Enum.at(&1, 2), &List.last/1)
      |> Enum.map(fn {v, ns} -> {v, Enum.sum(ns)} end)

    versions =
      totals |> Enum.sort_by(fn {v, n} -> {v == "$other", -n, v} end) |> Enum.map(&elem(&1, 0))

    %{
      kind: "release_adoption",
      interval: c.interval,
      timezone: prep.timezone,
      versions: versions,
      buckets: buckets,
      meta: meta([pair], [:raw])
    }
  end
end
