defmodule Ket.Insights.Retention do
  @moduledoc """
  Shapes retention rows (`Ket.Query.Retention`) into the response:

      %{kind: "retention", interval: "day", timezone: "Europe/Rome", retention_type: "first_time",
        periods: 4, cumulative: false, brackets: nil | [1, 2, 4], start_event: "...", return_event: "...",
        cohorts: [%{cohort: "2026-03-27T00:00:00+01:00", ts: 1774566000, size: 3, breakdown: nil | "value",
                    data: [%{period: 0, from: 0, to: 0, users: 3, pct: 100.0, incomplete: false}]}],
        average: %{data: [%{period: 0, users: 3, size: 3, pct: 100.0, weighted_pct: 100.0}]},
        breakdowns: nil | [%{breakdown: "value", cohorts: [...], average: %{data: [...]}}],
        meta: %{...}}

  A column covers periods `from..to` after the cohort period (one period each, or a bracket). Cells of
  columns that have not started by `now` are nil; `incomplete` marks the column holding `now`. `average`
  (per column, over the cohorts whose cell has started): `pct` is the mean of the cohorts' percentages
  (cohorts of size 0 left out), `weighted_pct` is their returning users over their summed sizes.
  With a breakdown, `cohorts` holds every breakdown value's cohorts and `breakdowns` groups them, largest first.
  """

  def shape(ast, prep, [{cur, res}], meta) do
    r = ast.retention
    [start | rest] = ast.series

    rows =
      if ast.breakdown, do: Enum.reject(res.rows, fn [bd | _] -> bd == "" end), else: res.rows

    cohorts = for row <- rows, do: cohort_row(row, r.bounds, ast.breakdown != nil)

    %{
      kind: "retention",
      interval: prep.interval,
      timezone: prep.timezone,
      retention_type: r.type,
      periods: r.periods,
      cumulative: r.cumulative,
      brackets: r.brackets,
      start_event: start.event,
      return_event: List.first(rest, start).event,
      cohorts: cohorts,
      average: average(cohorts, r.bounds),
      breakdowns: if(ast.breakdown, do: breakdowns(cohorts, r.bounds)),
      meta: meta.(ast, cur.plans, res)
    }
  end

  defp breakdowns(cohorts, bounds) do
    cohorts
    |> Enum.group_by(& &1.breakdown)
    |> Enum.map(fn {bd, cs} -> %{breakdown: bd, cohorts: cs, average: average(cs, bounds)} end)
    |> Enum.sort_by(fn b ->
      {b.breakdown == "$other", -Enum.sum(Enum.map(b.cohorts, & &1.size)), b.breakdown}
    end)
  end

  # `started`: periods begun by now; the column holding the last of them is still running
  defp cohort_row([bd, ts, cohort, started, cnt], bounds, bd?) do
    size = Enum.at(cnt, 0, 0)

    data =
      for {{lo, hi}, k} <- Enum.with_index(bounds) do
        users = if lo < started, do: Enum.at(cnt, k, 0)
        pct = if users && size > 0, do: Float.round(users * 100 / size, 2)

        %{
          period: k,
          from: lo,
          to: hi - 1,
          users: users,
          pct: pct,
          incomplete: lo <= started - 1 and started - 1 < hi
        }
      end

    %{
      cohort: Regex.replace(~r/([+-]\d\d)(\d\d)\z/, cohort, "\\1:\\2"),
      ts: ts,
      size: size,
      breakdown: if(bd?, do: bd),
      data: data
    }
  end

  defp average(cohorts, bounds) do
    data =
      for k <- 0..(length(bounds) - 1)//1 do
        cells =
          for c <- cohorts, cell <- [Enum.at(c.data, k)], cell.users != nil, do: {c.size, cell}

        users = cells |> Enum.map(fn {_, cell} -> cell.users end) |> Enum.sum()
        size = cells |> Enum.map(&elem(&1, 0)) |> Enum.sum()
        pcts = for {_, %{pct: p}} <- cells, p != nil, do: p

        %{
          period: k,
          users: users,
          size: size,
          pct: if(pcts != [], do: Float.round(Enum.sum(pcts) / length(pcts), 2)),
          weighted_pct: if(size > 0, do: Float.round(users * 100 / size, 2))
        }
      end

    %{data: data}
  end
end
