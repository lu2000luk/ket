defmodule Ket.Insights.TimeHeatmap do
  @moduledoc """
  Shapes time heatmap rows (`Ket.Query.TimeHeatmap`) into the response (15 §3.5):

      %{kind: "time_heatmap", axes: "weekday_hour", aggregate: "sum", timezone: "Europe/Rome",
        week_start: "locale", scale: "sqrt", weekend: [6, 7],
        rows: [1, …, 7], cols: [0, …, 23],          # date_hour rows / calendar cols: ISO dates (calendar: Mondays)
        segments: [%{key: "all", label: "All traffic",
                     cells: [[1, 16, 4]],            # [row, col, value]; zero cells left out
                     row_totals: [[1, 7]], col_totals: [[16, 4]], total: 7,
                     summary: %{kind: "peak", row: 1, col: 16, value: 4, share: 0.57, band: [16, 17]}}],
        meta: %{timezone: "Europe/Rome", timezone_source: "viewer" | "project" | "zone", project_timezone,
                aggregate: "sum", rollup: nil | "event_hourly", plans, sampled, cached, query_ms, …}}

  `average` divides every cell by its occurrences in the range and zone (`Ket.Query.TimeHeatmap.occurrences/4`,
  empty hours count), and the row, column and grand totals by the local days they span, so they read "per day".
  Uniques totals of `sum` are distinct counts (the statement's grouping sets); counting maths are integers there.
  `marginals: false` leaves `row_totals`/`col_totals` nil, `summary: false` the summary.

  The summary is facts only (`summary/4`, 15 §3.6); clients phrase it in the viewer's locale. `band` is the first and
  last hour (inclusive) of a run of up to 4 hours. SQL insights with `viz.type` `time_heatmap` get the same shape
  from their rows (`from_sql/2`), with totals summed by Ket.
  """
  alias Ket.Query.TimeHeatmap, as: Q

  @counting ~w(total unique_users unique_sessions)
  @max_segments 6

  def shape(ast, prep, [{cur, res} | _]) do
    o = ast.time_heatmap
    [s] = ast.series
    {from, to} = Q.bounds(prep)
    occ = Q.occurrences(o.axes, from, to, prep.timezone)
    rows = Enum.map(res.rows, &decode(&1, o.axes))
    avg? = o.aggregate == "average"
    ints? = not avg? and s.math in @counting

    segments =
      o.segments
      |> Enum.with_index()
      |> Enum.map(fn {seg, i} ->
        vals = for [r, c | vs] <- rows, do: {r, c, num(Enum.at(vs, i), ints?)}
        segment(seg, vals, o, occ, avg?)
      end)

    %{
      kind: "time_heatmap",
      axes: o.axes,
      aggregate: o.aggregate,
      timezone: prep.timezone,
      week_start: o.week_start,
      scale: o.scale,
      weekend: o.weekend,
      rows: Enum.map(occ.row_keys, &key/1),
      cols: Enum.map(occ.col_keys, &key/1),
      segments: segments,
      meta:
        Map.merge(res.meta, %{
          timezone: prep.timezone,
          timezone_source: prep.timezone_source,
          project_timezone: prep.project_timezone,
          aggregate: o.aggregate,
          plans: cur.plans,
          rollup: if(:rollup in cur.plans, do: "event_hourly"),
          sampled: ast.sampling,
          cached: Map.get(res.meta, :cached, false)
        })
    }
  end

  defp decode([r, c | vs], axes),
    do: [Q.decode_key(r, axes, :row), Q.decode_key(c, axes, :col) | vs]

  defp segment(seg, vals, o, occ, avg?) do
    {cells, rows, cols, total} = parts(vals, occ, avg?)
    # the summary's data threshold reads events, not per-day averages
    mass = if avg?, do: total * max(occ.days, 1), else: total

    %{
      key: seg.key,
      label: seg.label,
      cells:
        cells
        |> nonzero()
        |> Enum.sort_by(fn {r, c, _} -> {sort_key(r), sort_key(c)} end)
        |> Enum.map(fn {r, c, v} -> [key(r), key(c), v] end),
      row_totals: if(o.marginals, do: pairs(rows)),
      col_totals: if(o.marginals, do: pairs(cols)),
      total: total,
      summary: if(o.summary, do: summary(o.axes, nonzero(cells), mass, o.weekend))
    }
  end

  # {cells, row totals, column totals, grand total}; `average` divides each by its occurrences
  defp parts(vals, occ, avg?) do
    div = fn v, n -> if avg? and n > 0, do: v / n, else: v end

    cells =
      for {r, c, v} <- vals,
          r != nil and c != nil,
          do: {r, c, div.(v, Map.get(occ.cells, {r, c}, 1))}

    rows = for {r, nil, v} <- vals, r != nil, do: {r, div.(v, Map.get(occ.rows, r, 1))}
    cols = for {nil, c, v} <- vals, c != nil, do: {c, div.(v, Map.get(occ.cols, c, 1))}
    total = Enum.find_value(vals, 0, fn {r, c, v} -> if r == nil and c == nil, do: v end)
    {cells, rows, cols, div.(total, occ.days)}
  end

  defp nonzero(list), do: Enum.filter(list, &(elem(&1, tuple_size(&1) - 1) != 0))

  defp pairs(list),
    do:
      list
      |> nonzero()
      |> Enum.sort_by(&sort_key(elem(&1, 0)))
      |> Enum.map(fn {k, v} -> [key(k), v] end)

  # NULL (an empty aggregate, ClickHouse NaN) is 0; counting maths are integers
  defp num(nil, _ints?), do: 0
  defp num(v, true) when is_float(v), do: round(v)
  # JSON numbers of SQL results can be text (ClickHouse quotes 64-bit integers)
  defp num(v, _ints?) when is_binary(v) do
    case {Integer.parse(v), Float.parse(v)} do
      {{n, ""}, _} -> n
      {_, {f, _}} -> f
      _ -> 0
    end
  end

  defp num(v, _ints?), do: v

  defp key(%Date{} = d), do: Date.to_iso8601(d)
  defp key(k), do: k

  # ---- summary facts (15 §3.6) ----

  @doc """
  The summary facts of one segment: `cells` are `{row, col, value}` with value > 0 (rows ISO weekdays for
  `weekday_hour`, `Date`s for `date_hour`; `calendar` rows weekdays and cols week Mondays), `total` the events behind
  them, `weekend` the locale's weekend as ISO days. Rules in order: `sparse`, `flat`, then `peak_day` (`calendar`,
  `date_hour`) or `weekday_band`, `weekend` (`weekday_hour`) and `peak`.
  """
  @spec summary(String.t(), [{term, term, number}], number, [1..7]) :: map
  def summary(axes, cells, total, weekend) do
    values = Enum.map(cells, &elem(&1, 2))
    sum = Enum.sum(values)

    cond do
      total < 20 or length(cells) < 5 ->
        %{kind: "sparse"}

      Enum.max(values) <= 1.5 * sum / length(cells) ->
        %{kind: "flat"}

      axes in ~w(calendar date_hour) ->
        peak_day(axes, cells, sum)

      axes == "weekday_hour" ->
        weekday_band(cells, sum, weekend) || weekend(cells, sum, weekend) || peak(cells, sum)

      true ->
        peak(cells, sum)
    end
  end

  # weekdays hold >= 85 % and every weekday's peak hour falls in one run of at most 4 hours
  defp weekday_band(cells, sum, weekend) do
    days = Enum.reject(cells, fn {r, _, _} -> r in weekend end)
    share = share(days, sum)

    peaks =
      days
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {_, cs} -> cs |> max_cell() |> elem(1) end)
      |> Enum.uniq()

    with true <- share >= 0.85 and peaks != [],
         {start, span} when span < 4 <- arc(peaks) do
      %{kind: "weekday_band", band: [start, rem(start + span, 24)], share: round4(share)}
    else
      _ -> nil
    end
  end

  # the shortest run of consecutive hours (wrapping midnight) holding every hour: {first hour, length - 1}
  defp arc(hours) do
    hours
    |> Enum.map(fn start ->
      {start, hours |> Enum.map(&Integer.mod(&1 - start, 24)) |> Enum.max()}
    end)
    |> Enum.min_by(fn {start, span} -> {span, start} end)
  end

  defp weekend(cells, sum, weekend) do
    ends = Enum.filter(cells, fn {r, _, _} -> r in weekend end)
    share = share(ends, sum)

    if share >= 0.6 do
      {h, v} =
        ends
        |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
        |> Enum.map(fn {h, vs} -> {h, Enum.sum(vs)} end)
        |> Enum.sort_by(fn {h, v} -> {-v, h} end)
        |> hd()

      %{kind: "weekend", col: h, value: v, share: round4(share)}
    end
  end

  defp peak(cells, sum) do
    {r, c, v} = max_cell(cells)
    row = for {^r, h, x} <- cells, into: %{}, do: {h, x}

    %{
      kind: "peak",
      row: key(r),
      col: c,
      value: v,
      share: round4(v / sum),
      band: band(row, c, v)
    }
  end

  defp peak_day("calendar", cells, sum) do
    {r, c, v} = max_cell(cells)
    %{kind: "peak_day", date: key(Date.add(c, r - 1)), value: v, share: round4(v / sum)}
  end

  defp peak_day("date_hour", cells, sum) do
    {d, v} =
      cells
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 2))
      |> Enum.map(fn {d, vs} -> {d, Enum.sum(vs)} end)
      |> Enum.sort_by(fn {d, v} -> {-v, Date.to_gregorian_days(d)} end)
      |> hd()

    {_, h, _} = cells |> Enum.filter(&(elem(&1, 0) == d)) |> max_cell()
    %{kind: "peak_day", date: key(d), col: h, value: v, share: round4(v / sum)}
  end

  # the largest cell; ties go to the earliest row, then hour
  defp max_cell(cells), do: Enum.min_by(cells, fn {r, c, v} -> {-v, sort_key(r), sort_key(c)} end)

  defp sort_key(%Date{} = d), do: Date.to_gregorian_days(d)
  defp sort_key(k), do: k

  # the hours around `peak` (wrapping midnight, at most 4) whose cells reach 70 % of it, the larger side first
  defp band(row, peak, v) do
    min = 0.7 * v
    at = &Map.get(row, Integer.mod(&1, 24), 0)

    {lo, hi} =
      Enum.reduce_while(1..3, {peak, peak}, fn _, {lo, hi} ->
        l = at.(lo - 1)
        r = at.(hi + 1)

        cond do
          r >= min and r > l -> {:cont, {lo, hi + 1}}
          l >= min -> {:cont, {lo - 1, hi}}
          r >= min -> {:cont, {lo, hi + 1}}
          true -> {:halt, {lo, hi}}
        end
      end)

    [Integer.mod(lo, 24), Integer.mod(hi, 24)]
  end

  defp share(cells, sum),
    do: if(sum > 0, do: (cells |> Enum.map(&elem(&1, 2)) |> Enum.sum()) / sum, else: 0)

  defp round4(x), do: Float.round(x / 1, 4)

  # ---- SQL insights (15 §3.8) ----

  @doc """
  The heatmap of a SQL insight's result (`%{columns: [%{name}], rows: [[…]]}`) under its `viz`
  (`%{"type" => "time_heatmap", "axes", "row", "col", "value", "segment"?}`): cells summed per (segment, row, col),
  totals summed (so a distinct-count value's totals are sums, not distinct counts), summary facts as for the kind.
  Rows and columns: weekdays 1..7, days 1..31 and hours 0..23 for those axes, else the values that occur.
  """
  @spec from_sql(map, map) :: map
  def from_sql(%{columns: columns, rows: rows}, viz) do
    axes = viz["axes"] || "weekday_hour"
    names = Enum.map(columns, & &1.name)
    at = fn col -> Enum.find_index(names, &(&1 == col)) end
    {ri, ci, vi, si} = {at.(viz["row"]), at.(viz["col"]), at.(viz["value"]), at.(viz["segment"])}

    if Enum.any?([ri, ci, vi], &is_nil/1) do
      %{
        kind: "time_heatmap",
        axes: axes,
        error: "viz row, col and value must name result columns"
      }
    else
      # values that are not numbers (an Array or Map column) are left out instead of failing the run
      data =
        for row <- rows,
            v = num(Enum.at(row, vi), false),
            is_number(v),
            do:
              {si && to_string(Enum.at(row, si)), key_val(Enum.at(row, ri)),
               key_val(Enum.at(row, ci)), v}

      # the first @max_segments segment values, in result order (15 §3.1)
      by_seg = Enum.group_by(data, &elem(&1, 0))
      seg_keys = data |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.take(@max_segments)

      %{
        kind: "time_heatmap",
        axes: axes,
        aggregate: "sum",
        rows: sql_keys(axes, :row, Enum.map(data, &elem(&1, 1))),
        cols: sql_keys(axes, :col, Enum.map(data, &elem(&1, 2))),
        segments: Enum.map(seg_keys, &sql_segment(&1, by_seg[&1], axes, viz)),
        meta: %{source: "sql", totals: "sum"}
      }
    end
  end

  defp sql_segment(k, data, axes, viz) do
    cells =
      for({^k, r, c, v} <- data, r != nil and c != nil, do: {{r, c}, v})
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{r, c}, vs} -> {r, c, Enum.sum(vs)} end)
      |> nonzero()
      |> Enum.sort()

    sums = fn i ->
      cells
      |> Enum.group_by(&elem(&1, i), &elem(&1, 2))
      |> Enum.map(fn {x, vs} -> {x, Enum.sum(vs)} end)
    end

    total = cells |> Enum.map(&elem(&1, 2)) |> Enum.sum()
    weekend = viz["weekend"] || [6, 7]

    %{
      key: k || "all",
      label: k,
      cells: Enum.map(cells, &Tuple.to_list/1),
      row_totals: sums.(0) |> nonzero() |> Enum.sort() |> Enum.map(&Tuple.to_list/1),
      col_totals: sums.(1) |> nonzero() |> Enum.sort() |> Enum.map(&Tuple.to_list/1),
      total: total,
      summary: sql_summary(axes, cells, total, weekend)
    }
  end

  # SQL date keys are text: `date_hour` gets the hour rules (peak and band), `calendar` (no hour) none
  defp sql_summary("calendar", _cells, _total, _weekend), do: nil

  # the hour rules need integer hours (a text column such as '16:00' has none)
  defp sql_summary(axes, cells, total, weekend) do
    if Enum.all?(cells, fn {_, c, _} -> is_integer(c) end),
      do: sql_hour_summary(axes, cells, total, weekend)
  end

  defp sql_hour_summary("weekday_hour", cells, total, weekend),
    do: summary("weekday_hour", cells, total, weekend)

  defp sql_hour_summary(_axes, cells, total, weekend),
    do: summary("monthday_hour", cells, total, weekend)

  defp key_val(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> v
    end
  end

  defp key_val(v) when is_float(v), do: trunc(v)
  defp key_val(v), do: v

  defp sql_keys(axes, :row, _) when axes in ~w(weekday_hour calendar), do: Enum.to_list(1..7)
  defp sql_keys("monthday_hour", :row, _), do: Enum.to_list(1..31)
  defp sql_keys(axes, :col, _) when axes != "calendar", do: Enum.to_list(0..23)

  defp sql_keys(_axes, _part, seen),
    do: seen |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()
end
