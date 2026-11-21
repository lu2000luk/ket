defmodule Ket.Insights.Web do
  @moduledoc """
  Shapes the web analytics statements (`Ket.Query.Web`) into the response:

      %{kind: "web", interval: "day", timezone: "Europe/Rome",
        overview: %{visitors: 7, pageviews: 13, sessions: 7, bounce_rate: 0.2857 | nil,
                    avg_session_duration: 324.1 | nil},          # seconds; nil without sessions
        series: [%{bucket: "2026-03-10T00:00:00+01:00", ts: 1773097200, visitors: 5, pageviews: 8, sessions: 5}],
        tables: %{pages: [%{value: "/", visitors: 5, pageviews: 5}],
                  entry_pages: [%{value: "/", visitors: 3, sessions: 3, bounce_rate: 0.333}], ...},
        compare: nil | %{overview: ..., series: ...},           # the previous period
        meta: %{query_ms, rows_read, bytes_read, plans, rollup: "web_hourly" | nil, sampled: nil, cached: false}}

  Series visitors are per bucket (not additive). An empty value in a table is the empty string (direct traffic,
  unknown device, ...). `tables` has every key of `Ket.Query.Web.dims/0` plus `pages`.
  """
  alias Ket.Query.Result
  alias Ket.Query.Web

  def shape(q, prep, pairs) do
    by = Map.new(pairs, fn {c, r} -> {{c.kind, c.period}, r} end)
    plans = pairs |> Enum.flat_map(fn {c, _} -> c.plans end) |> Enum.uniq()

    %{
      kind: "web",
      interval: prep.interval,
      timezone: prep.timezone,
      overview: overview(by[{:web_overview, :current}]),
      series: series(by[{:web_series, :current}]),
      tables: tables(by[{:web_pages, :current}], by[{:web_tables, :current}]),
      compare:
        if(q.compare,
          do: %{
            overview: overview(by[{:web_overview, :previous}]),
            series: series(by[{:web_series, :previous}])
          }
        ),
      meta: meta(pairs, plans)
    }
  end

  defp overview(%Result{rows: [[pvs, vis, ses, bounces, avg]]}) do
    %{
      visitors: vis,
      pageviews: pvs,
      sessions: ses,
      bounce_rate: rate(bounces, ses),
      avg_session_duration: if(ses > 0, do: avg)
    }
  end

  defp series(%Result{rows: rows}) do
    for [ts, bucket, pvs, vis, ses] <- rows,
        do: %{
          bucket: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, bucket, "\\1:\\2"),
          ts: ts,
          visitors: vis,
          pageviews: pvs,
          sessions: ses
        }
  end

  defp tables(%Result{rows: pages}, %Result{rows: rows}) do
    by_dim = Enum.group_by(rows, &hd/1)

    dims =
      Map.new(Web.dims(), fn d ->
        rows =
          for [_, value, vis, ses, bounces] <- Map.get(by_dim, d, []),
              do: %{value: value, visitors: vis, sessions: ses, bounce_rate: rate(bounces, ses)}

        {String.to_atom(d), rows}
      end)

    Map.put(
      dims,
      :pages,
      for([v, vis, pvs] <- pages, do: %{value: v, visitors: vis, pageviews: pvs})
    )
  end

  defp rate(_, 0), do: nil
  defp rate(n, d), do: n / d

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
end
