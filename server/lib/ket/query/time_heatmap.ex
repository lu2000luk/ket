defmodule Ket.Query.TimeHeatmap do
  @moduledoc """
  Time heatmap compiler (15 §3): one series (`$any` = every event) counted per local weekday × hour
  (`weekday_hour`), day of month × hour (`monthday_hour`), date × hour (`date_hour`) or ISO week × weekday
  (`calendar`) in the query's zone, with every segment a conditional aggregate of the same scan and the row,
  column and grand totals in the same statement (`GROUP BY CUBE(r, c)`, the grouping sets `(r, c), (r), (c), ()`;
  ClickHouse needs `group_by_use_nulls = 1` so a rolled-up key is NULL), so the totals of uniques are distinct
  counts.

      inner:  SELECT <row> AS r, <col> AS c[, <occurrence> AS o], [u | x,] (<segment k>) AS k0, … FROM events WHERE …
      sum:    SELECT r, c, <agg over k0> AS s0, … FROM (inner) GROUP BY CUBE(r, c)
      average: the same over `SELECT o, r, c, <agg over k0> AS v0, … FROM (inner) GROUP BY o, r, c` (one row per
               local hour, per day for `calendar`), summed; `Ket.Insights.TimeHeatmap` divides by the occurrences.
               Uniques of the hour axes take rows and the grand total from a second branch per local day (`dd`).

  Keys are integers on every backend: ISO weekday 1..7, hour 0..23, day of month 1..31, the local date as days
  since 1970-01-01 (`date_hour` rows) and the ISO week as `(day number + 3) div 7` (`calendar` columns; week `w`
  starts on 1969-12-29 + 7 w). The occurrence key of the hour axes is the local hour as
  `intDiv(epoch + s, 3600)`, `s` the zone's sub-hour offset, so the two 01:00 hours of a fall-back day stay two
  occurrences. Output columns: `r`, `c`, `s0`…`s<n>` (Float64).

  Planner: `event_hourly` serves `math: total` without filters, with every segment `bots: exclude` and no
  segment filters, hour-aligned bounds and a zone whose offset is a whole hour over the whole range (`ctx.rollup_tz_ok`;
  Asia/Kolkata, Asia/Kathmandu read raw events).

  `bounds/1` and `occurrences/4` resolve the range in Elixir the way `Ket.Query.Range.with_sql/4` does in the
  database, for the `average` denominators and the row and column lists.
  """
  alias Ket.Error
  alias Ket.Query.Ast.TimeHeatmap, as: Options

  alias Ket.Query.{
    Ast,
    Compiled,
    Ctx,
    Filter,
    Groups,
    Limits,
    Params,
    Prop,
    Range,
    Retention,
    Trends,
    Validate
  }

  @axes ~w(weekday_hour monthday_hour date_hour calendar)
  @maths ~w(total unique_users unique_sessions sum avg min max median p75 p90 p95 p99)
  @quantiles %{
    "median" => "0.5",
    "p75" => "0.75",
    "p90" => "0.9",
    "p95" => "0.95",
    "p99" => "0.99"
  }
  # the cell limits of 15 §3.1: 2 208 hours, 1 096 days
  @max_days %{"date_hour" => 92, "calendar" => 1096}
  @max_segments 6
  @zero_uuid "toUUID('00000000-0000-0000-0000-000000000000')"
  # day 0 of the `calendar` week index: the Monday before 1970-01-01
  @week0 ~D[1969-12-29]
  @epoch ~D[1970-01-01]

  @doc "The axes the kind draws."
  def axes, do: @axes

  @doc "The maths a cell can take (15 §3.2)."
  def maths, do: @maths

  @doc """
  `{zone, source}`: `viewer` takes `date_range.timezone` (the client's zone; without one the project's), `project`
  (default) the project's, any other value is a fixed IANA name (`zone`).
  """
  @spec timezone(Ast.t(), String.t()) :: {String.t(), String.t()}
  def timezone(%Ast{date_range: dr, time_heatmap: o}, project_tz) do
    case o && o.timezone do
      "viewer" when is_binary(dr.timezone) -> {dr.timezone, "viewer"}
      tz when tz in [nil, "project", "viewer"] -> {project_tz, "project"}
      tz -> {tz, "zone"}
    end
  end

  @doc "Kind checks against the resolved range; fills the options' defaults and checks the segments."
  @spec validate(Ast.t(), Ctx.t(), DateTime.t(), DateTime.t()) ::
          {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{series: series} = ast, %Ctx{limits: limits}, from, to) do
    o = ast.time_heatmap || %Options{}
    axes = o.axes || "weekday_hour"
    max_days = @max_days[axes]
    math = hd(series).math

    checks = [
      {length(series) == 1, "time_heatmap takes exactly one series"},
      {math in @maths, "time_heatmap takes math #{Enum.join(@maths, ", ")}"},
      {ast.breakdown == nil, "time_heatmap takes no breakdown: use time_heatmap.segments"},
      {Enum.all?([ast.formula, ast.compare, ast.compare_to], &is_nil/1),
       "time_heatmap takes no formula or compare"},
      # the range is estimated within a day
      {max_days == nil or DateTime.diff(to, from) <= (max_days + 1) * 86_400,
       "axes #{axes} is limited to ranges of #{max_days} days"},
      {ast.sampling == nil or math in ~w(total sum),
       "sampling is only supported for math total and sum"}
    ]

    with :ok <- first_failed(checks),
         {:ok, segments} <- segments(o.segments, ast, limits) do
      {:ok, %{ast | time_heatmap: defaults(%{o | axes: axes, segments: segments})}}
    end
  end

  defp defaults(o) do
    %{
      o
      | aggregate: o.aggregate || "sum",
        timezone: o.timezone || "project",
        week_start: o.week_start || "locale",
        scale: o.scale || "sqrt",
        marginals: o.marginals != false,
        summary: o.summary != false,
        weekend: Enum.uniq(o.weekend || [6, 7])
    }
  end

  defp first_failed(checks) do
    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> :ok
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  defp segments(list, ast, _limits) when list in [nil, []],
    do: {:ok, [%{key: "all", label: nil, bots: default_bots(ast), filters: []}]}

  defp segments(list, ast, limits) do
    keys = Enum.map(list, & &1.key)

    cond do
      length(list) > @max_segments ->
        {:error, Error.new(:invalid_input, "at most #{@max_segments} segments")}

      length(Enum.uniq(keys)) != length(keys) ->
        {:error, Error.new(:invalid_input, "segment keys must be unique")}

      true ->
        all_ok(list, &segment(&1, ast, limits))
    end
  end

  # `{:ok, mapped}` or the first error
  defp all_ok(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, acc ++ [y]}}
        error -> {:halt, error}
      end
    end)
  end

  defp segment(seg, ast, limits) do
    case Validate.filters(seg[:filters] || [], limits) do
      {:ok, fs} ->
        {:ok,
         %{key: seg.key, label: seg[:label], bots: seg[:bots] || default_bots(ast), filters: fs}}

      {:error, e} ->
        {:error, %{e | details: Map.put(e.details, :segment, seg.key)}}
    end
  end

  defp default_bots(ast), do: if(ast.exclude_bots == false, do: "include", else: "exclude")

  # ---- compile ----

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    o = ast.time_heatmap
    [s] = ast.series
    plan = plan(s, ast, prep, ctx)
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, "hour", period, params)
    {inner, aggs, params} = inner(plan, s, ast, prep, ctx, params)

    sql = """
    WITH #{with_sql}
    #{outer(o.aggregate, inner, aggs, per_day?(s, o))}
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :time_heatmap,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment) ++ [group_by_use_nulls: 1],
       period: period,
       interval: "hour",
       timezone: prep.timezone,
       plans: [plan]
     }}
  end

  defp outer("sum", inner, aggs, _per_day?) do
    """
    SELECT r, c, #{Enum.map_join(Enum.with_index(aggs), ", ", fn {a, i} -> "#{a} AS s#{i}" end)}
    FROM (
    #{inner}) GROUP BY CUBE(r, c)\
    """
  end

  # uniques of the hour axes: cells and columns per local hour, rows and the grand total per local day (`dd`), so
  # a Monday total is the distinct users of each Monday, not a sum of hourly distinct counts; ROLLUP(c, r) without
  # its () set, as Doris reads a `(r, c)` grouping set as a struct
  defp outer("average", inner, aggs, true) do
    per = Enum.map_join(Enum.with_index(aggs), ", ", fn {a, i} -> "#{a} AS v#{i}" end)
    sums = Enum.map_join(0..(length(aggs) - 1), ", ", &"toFloat64(sum(v#{&1})) AS s#{&1}")
    cols = Enum.map_join(0..(length(aggs) - 1), ", ", &"s#{&1}")

    """
    SELECT r, c, #{cols}
    FROM (
      SELECT r, c, #{sums}
      FROM (
        SELECT o, r, c, #{per}
        FROM (
    #{inner}    ) GROUP BY o, r, c
      ) GROUP BY ROLLUP(c, r) HAVING c IS NOT NULL
      UNION ALL
      SELECT r, NULL AS c, #{sums}
      FROM (
        SELECT dd, r, #{per}
        FROM (
    #{inner}    ) GROUP BY dd, r
      ) GROUP BY ROLLUP(r)
    )\
    """
  end

  # per occurrence first (an occurrence without a matching event of a segment is 0, not NULL or NaN), then summed
  defp outer("average", inner, aggs, false) do
    per = Enum.map_join(Enum.with_index(aggs), ", ", fn {a, i} -> "#{a} AS v#{i}" end)
    sums = Enum.map_join(0..(length(aggs) - 1), ", ", &"toFloat64(sum(v#{&1})) AS s#{&1}")

    """
    SELECT r, c, #{sums}
    FROM (
      SELECT o, r, c, #{per}
      FROM (
    #{inner}  ) GROUP BY o, r, c
    ) GROUP BY CUBE(r, c)\
    """
  end

  # `calendar` occurrences are already days; the rollup serves only `total`
  defp per_day?(s, o),
    do:
      o.aggregate == "average" and o.axes != "calendar" and
        s.math in ~w(unique_users unique_sessions)

  @doc false
  # :rollup (event_hourly) or :raw
  def plan(s, ast, prep, ctx) do
    if ctx.prefer != :raw and rollup_shape?(s, ast, prep) and rollup_window?(prep, ctx),
      do: :rollup,
      else: :raw
  end

  # a total of events without filters, bots excluded (the rollup holds none)
  defp rollup_shape?(s, ast, prep) do
    s.math == "total" and s.filters == [] and ast.filters == [] and ast.sampling == nil and
      ast.aggregation_group_type == nil and
      Enum.all?(ast.time_heatmap.segments, &(&1.bots == "exclude" and &1.filters == [])) and
      (not ast.exclude_test_accounts or prep.test_filters == [])
  end

  defp rollup_window?(%{range: {from, to}} = prep, ctx) do
    Range.hour_aligned?(from) and Range.hour_aligned?(to) and
      (prep.timezone == "UTC" or ctx.rollup_tz_ok)
  end

  # {inner SELECT, one aggregate per segment, params}
  defp inner(:rollup, s, ast, prep, ctx, params) do
    o = ast.time_heatmap
    {evs, params} = Filter.event_preds(s.event, params)
    {r, c} = keys(o.axes, "hour")

    sql = """
      SELECT #{r} AS r, #{c} AS c#{occurrence(o, "hour", prep)}, count AS n
      FROM #{ctx.database}.event_hourly
      WHERE env_id = {env:UUID}#{Enum.map_join(evs, &(" AND " <> &1))} AND hour >= from_ts AND hour < to_ts
    """

    {sql, Enum.map(o.segments, fn _ -> "toFloat64(sum(n))" end), params}
  end

  defp inner(:raw, s, ast, prep, ctx, params) do
    o = ast.time_heatmap
    all_exclude? = Enum.all?(o.segments, &(&1.bots == "exclude"))
    {evs, params} = Filter.event_preds(s.event, params)
    {preds, params} = Enum.map_reduce(s.filters, params, &Filter.sql(&1, ctx, &2))
    {where, params} = Retention.where(%{ast | exclude_bots: all_exclude?}, prep, ctx, params)

    {conds, params} =
      Enum.map_reduce(o.segments, params, &segment_cond(&1, not all_exclude?, ctx, &2))

    {r, c} = keys(o.axes, "ts")
    ks = conds |> Enum.with_index() |> Enum.map_join(fn {k, i} -> ", #{k} AS k#{i}" end)
    w = Enum.join([where | evs ++ ["ts >= from_ts", "ts < to_ts" | preds]], "\n        AND ")

    sql = """
      SELECT #{r} AS r, #{c} AS c#{occurrence(o, "ts", prep)}#{day_col(s, o)}#{value_col(s, ctx)}#{ks}
      FROM #{Trends.sample_tbl(ctx, ast)}
      WHERE #{w}
    """

    aggs = for i <- 0..(length(conds) - 1), do: agg(s, "k#{i}", ast)
    {sql, aggs, params}
  end

  defp segment_cond(seg, bots?, ctx, params) do
    bots =
      case {bots?, seg.bots} do
        {true, "exclude"} -> ["is_bot = 0"]
        {true, "only"} -> ["is_bot = 1"]
        _ -> []
      end

    {preds, params} = Enum.map_reduce(seg.filters, params, &Filter.sql(&1, ctx, &2))

    case bots ++ preds do
      [] -> {"(1 = 1)", params}
      l -> {"(" <> Enum.join(l, " AND ") <> ")", params}
    end
  end

  # {row, col} of a timestamp column in the `tz` param's zone
  defp keys("weekday_hour", t), do: {weekday(t), hour(t)}
  defp keys("monthday_hour", t), do: {"toDayOfMonth(#{t}, {tz:String})", hour(t)}
  defp keys("date_hour", t), do: {"toRelativeDayNum(#{t}, {tz:String})", hour(t)}

  defp keys("calendar", t),
    do: {weekday(t), "intDiv(toRelativeDayNum(#{t}, {tz:String}) + 3, 7)"}

  defp weekday(t), do: "toDayOfWeek(#{t}, 0, {tz:String})"
  defp hour(t), do: "toHour(#{t}, {tz:String})"

  # the occurrence a row belongs to (`average` only): the local hour, the local day for `calendar`
  defp occurrence(%{aggregate: "sum"}, _t, _prep), do: ""

  defp occurrence(%{axes: "calendar"}, t, _prep),
    do: ", toRelativeDayNum(#{t}, {tz:String}) AS o"

  defp occurrence(_o, t, prep) do
    epoch = "toUnixTimestamp(#{t})"

    case sub_hour(prep) do
      0 -> ", intDiv(#{epoch}, 3600) AS o"
      s -> ", intDiv(#{epoch} + #{s}, 3600) AS o"
    end
  end

  # shortcut: the zone's sub-hour offset at the range start; a zone whose half hour changes inside the range
  # (Australia/Lord_Howe) splits occurrences there. Upgrade to a per-row offset if that zone matters.
  defp sub_hour(prep) do
    case DateTime.shift_zone(prep.from, prep.timezone) do
      {:ok, l} -> Integer.mod(l.utc_offset + l.std_offset, 3600)
      _ -> 0
    end
  end

  defp day_col(s, o),
    do: if(per_day?(s, o), do: ", toRelativeDayNum(ts, {tz:String}) AS dd", else: "")

  defp value_col(%{math: "total"}, _ctx), do: ""
  defp value_col(%{math: "unique_users"}, ctx), do: ", #{Groups.actor(ctx)} AS u"
  defp value_col(%{math: "unique_sessions"}, _ctx), do: ", session_id AS u"

  defp value_col(s, _ctx) do
    {:ok, ref} = Prop.resolve("event", s.prop)
    {_, _, nx} = Prop.exprs(ref)
    ", #{nx} AS x"
  end

  defp agg(s, k, ast) do
    scale = if ast.sampling, do: " * #{1 / ast.sampling}", else: ""

    case s.math do
      "total" -> "toFloat64(countIf(#{k}))#{scale}"
      "unique_users" -> "toFloat64(#{d().uniq("u", :approx, k)})"
      "unique_sessions" -> "toFloat64(#{d().uniq("u", :approx, "#{k} AND u != #{@zero_uuid}")})"
      "sum" -> "toFloat64(sumIf(x, #{k}))#{scale}"
      m when m in ~w(avg min max) -> "toFloat64(#{m}If(x, #{k}))"
      m -> "toFloat64(quantileIf(#{@quantiles[m]})(x, #{k}))"
    end
    |> per_occurrence(k, ast)
  end

  defp per_occurrence(a, k, %{time_heatmap: %{aggregate: "average"}}),
    do: "if(countIf(#{k}) = 0, 0, #{a})"

  defp per_occurrence(a, _k, _ast), do: a

  defp d, do: Ket.Analytics.dialect()

  # ---- the range in Elixir ----

  @doc """
  The UTC bounds `{from, to}` (half-open, `to` capped at now + 1 ms) of a validated range (`prep`: `range`,
  `timezone`, `now`), resolved like `Ket.Query.Range.with_sql/4`. A local time in a DST gap or fold takes the later
  instant.
  """
  @spec bounds(map) :: {DateTime.t(), DateTime.t()}
  def bounds(%{range: {f, t}, timezone: tz, now: now}) do
    cap = DateTime.add(now, 1, :millisecond)
    {side(f, :from, tz, now), Enum.min([side(t, :to, tz, now), cap], DateTime)}
  end

  defp side(:now, _side, _tz, now), do: DateTime.add(now, 1, :millisecond)
  defp side({:instant, dt}, _side, _tz, _now), do: dt
  defp side({:local, n}, _side, tz, _now), do: from_local(n, tz)
  defp side({:date, d}, :from, tz, _now), do: from_local(NaiveDateTime.new!(d, ~T[00:00:00]), tz)

  defp side({:date, d}, :to, tz, _now),
    do: from_local(NaiveDateTime.new!(Date.add(d, 1), ~T[00:00:00]), tz)

  defp side({:rel, n, unit}, side, tz, now) do
    floored = now |> back(n, unit, tz) |> floor_unit(unit, tz)
    if side == :from, do: floored, else: forward(floored, unit, tz)
  end

  defp back(t, n, unit, _tz) when unit in ~w(minute hour),
    do: DateTime.add(t, -n * Range.unit_secs(unit), :second)

  defp back(t, n, unit, tz),
    do: t |> local(tz) |> NaiveDateTime.shift([{shift_key(unit), -n}]) |> from_local(tz)

  defp forward(t, unit, _tz) when unit in ~w(minute hour),
    do: DateTime.add(t, Range.unit_secs(unit), :second)

  defp forward(t, unit, tz),
    do: t |> local(tz) |> NaiveDateTime.shift([{shift_key(unit), 1}]) |> from_local(tz)

  defp shift_key(unit), do: String.to_existing_atom(unit)

  # minute and hour windows are epoch-aligned (UTC), longer ones start at local midnight
  defp floor_unit(t, unit, _tz) when unit in ~w(minute hour) do
    secs = Range.unit_secs(unit)
    DateTime.from_unix!(div(DateTime.to_unix(t), secs) * secs)
  end

  defp floor_unit(t, unit, tz) do
    d = t |> local(tz) |> NaiveDateTime.to_date()

    start =
      case unit do
        "day" -> d
        "week" -> Date.beginning_of_week(d, :monday)
        "month" -> Date.beginning_of_month(d)
        "year" -> Date.new!(d.year, 1, 1)
      end

    from_local(NaiveDateTime.new!(start, ~T[00:00:00]), tz)
  end

  defp local(t, tz), do: t |> DateTime.shift_zone!(tz) |> DateTime.to_naive()

  defp from_local(n, tz) do
    case DateTime.from_naive(n, tz) do
      {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
      {:ambiguous, _first, later} -> DateTime.shift_zone!(later, "Etc/UTC")
      {:gap, _before, later} -> DateTime.shift_zone!(later, "Etc/UTC")
    end
  end

  @doc """
  The occurrences of every cell, row and column of `axes` in `[from, to)` and zone `tz` (15 §3.2), and the row and
  column keys the result lists: `%{cells: %{{r, c} => n}, rows: %{r => days}, cols: %{c => days}, days: n,
  row_keys: [...], col_keys: [...]}`. Hour cells count the local hours that overlap the range (none on a
  spring-forward hour, two on a fall-back hour); rows, columns and the whole grid count local days, so their
  averages are per day. Dates are `Date`s (`calendar` columns: the week's Monday).
  """
  @spec occurrences(String.t(), DateTime.t(), DateTime.t(), String.t()) :: map
  def occurrences(axes, from, to, tz) do
    first = from |> local(tz) |> NaiveDateTime.to_date()
    last = to |> DateTime.add(-1, :millisecond) |> local(tz) |> NaiveDateTime.to_date()

    dates =
      if Date.compare(first, last) == :gt, do: [], else: Enum.to_list(Date.range(first, last))

    slots = slots(axes, dates, from, to, tz)

    %{
      cells: Enum.frequencies_by(slots, &elem(&1, 1)),
      rows: per_day(slots, fn {r, _c} -> r end),
      cols: per_day(slots, fn {_r, c} -> c end),
      days: slots |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length(),
      row_keys: row_keys(axes, dates),
      col_keys: col_keys(axes, dates)
    }
  end

  # [{date, {r, c}}] per occurrence
  defp slots("calendar", dates, _from, _to, _tz),
    do: for(d <- dates, do: {d, {Date.day_of_week(d), week_start(d)}})

  defp slots(axes, dates, from, to, tz) do
    for d <- dates,
        h <- 0..23,
        start <- hour_starts(d, h, tz),
        DateTime.compare(start, to) == :lt,
        DateTime.compare(DateTime.add(start, 3600), from) == :gt,
        do: {d, {row(axes, d), h}}
  end

  defp row("weekday_hour", d), do: Date.day_of_week(d)
  defp row("monthday_hour", d), do: d.day
  defp row("date_hour", d), do: d

  defp hour_starts(d, h, tz) do
    case DateTime.new(d, Time.new!(h, 0, 0), tz) do
      {:ok, dt} -> [dt]
      {:ambiguous, a, b} -> [a, b]
      {:gap, _, _} -> []
    end
  end

  # distinct days per row (or column) key
  defp per_day(slots, part) do
    slots
    |> Enum.map(fn {d, key} -> {part.(key), d} end)
    |> Enum.uniq()
    |> Enum.frequencies_by(&elem(&1, 0))
  end

  defp row_keys(axes, _dates) when axes in ~w(weekday_hour calendar), do: Enum.to_list(1..7)
  defp row_keys("monthday_hour", _dates), do: Enum.to_list(1..31)
  defp row_keys("date_hour", dates), do: dates

  defp col_keys("calendar", dates), do: dates |> Enum.map(&week_start/1) |> Enum.uniq()
  defp col_keys(_axes, _dates), do: Enum.to_list(0..23)

  @doc "The Monday of `d`'s ISO week."
  def week_start(d), do: Date.beginning_of_week(d, :monday)

  @doc "A result key as the database returns it, decoded: day numbers and week indexes become `Date`s."
  def decode_key(nil, _axes, _part), do: nil
  def decode_key(n, "date_hour", :row), do: Date.add(@epoch, int(n))
  def decode_key(n, "calendar", :col), do: Date.add(@week0, 7 * int(n))
  def decode_key(n, _axes, _part), do: int(n)

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(n) when is_binary(n), do: String.to_integer(n)
end
