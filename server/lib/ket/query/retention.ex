defmodule Ket.Query.Retention do
  @moduledoc """
  Retention compiler (02 §10.3). AST: `series[0]` is the start event, `series[1]` the return event (default:
  the start event), each with its own filters; `interval` is the cohort period (any window unit, 01 §4.9);
  `retention: %{type, periods}`:

    * `first_time` (default): a user's cohort is the period of their first start event within `date_range`
      (02 §10.3: earlier history is not read, so the cost follows the range, not the env's age);
      `recurring`: the user joins the cohort of every period in the range with a start event.
    * `periods` (default 8): columns 0..periods-1. Period 0 is the cohort size; period k counts cohort users
      with a return event k periods after the cohort period.

  One statement: per canonical user (`ket_canon`) the start periods and the set of return periods, as integer
  period indexes (calendar-aligned in the timezone), then one row per cohort with `sumForEach` over the
  per-user hit arrays, `WITH FILL` so every cohort of the range exists. Return periods are a per-user bitmap,
  so a lookup costs O(log) per (start, period) instead of a scan of the user's return periods.

  Options beyond 02 §10.3 (designed like PostHog and Amplitude):

    * `cumulative: true` ("unbounded" retention): a cohort user counts for period k when they returned in
      period k or any later period read (up to `periods` after the range);
    * `brackets: [b1, b2, ...]`: the columns after period 0 cover b1, b2, ... periods each (`[1, 2, 4]` =
      periods 1, 2-3, 4-7); a user counts for a bracket when they returned in any of its periods;
    * `breakdown` (event, user or group scope): the value of the user's first start event in the range (one
      value per user, so a user is in one breakdown's cohorts only); the top `limit` values by users and
      `$other`, like trends.

  Output columns: `bd` (breakdown value, `''` without one), `ts` (cohort start, epoch seconds), `cohort`
  (local ISO 8601), `started` (periods that have started by `now`, the last of them still running) and `cnt`
  (`Array(UInt64)`, one per column, `[]` for an empty cohort).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Groups, Limits, Params, Range, Trends}

  @default_periods 8
  @max_periods 100

  @doc "Retention-only checks; fills `retention` defaults."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    r = ast.retention || %{}
    brackets = r[:brackets]
    periods = if brackets, do: length(brackets) + 1, else: r[:periods] || @default_periods
    bounds = bounds(brackets, periods)

    checks = [
      {length(ast.series) <= 2,
       "retention takes a start event and an optional return event in series"},
      {Enum.all?(ast.series, &(&1.math in [nil, "total"] and &1.prop in [nil, ""])),
       "retention series take no math or prop"},
      {Enum.all?([ast.formula, ast.compare, ast.sampling], &is_nil/1),
       "retention takes no formula, compare or sampling"},
      {periods in 1..@max_periods//1, "retention periods must be 1..#{@max_periods}"},
      {elem(List.last(bounds), 1) <= @max_periods,
       "retention brackets cover at most #{@max_periods} periods"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil ->
        {:ok,
         %{
           ast
           | retention: %{
               type: r[:type] || "first_time",
               periods: periods,
               cumulative: r[:cumulative] == true,
               brackets: brackets,
               bounds: bounds
             }
         }}

      {_, msg} ->
        {:error, Error.new(:invalid_input, msg)}
    end
  end

  # `[{lo, hi}]` per column: the periods after the cohort period it covers, `lo <= k < hi`
  defp bounds(nil, n), do: for(k <- 0..(n - 1)//1, do: {k, k + 1})

  defp bounds(brackets, _) do
    [{0, 1} | Enum.scan(brackets, {0, 1}, fn b, {_, hi} -> {hi, hi + b} end)]
  end

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    %{type: type, bounds: bounds} = ast.retention
    # periods read after the range: up to the end of the last column
    n = bounds |> List.last() |> elem(1)
    unit = prep.interval
    u = Range.interval_sql(unit)
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, unit, period, params)

    [start | rest] = ast.series
    ret = List.first(rest, start)
    {sc, params} = event_cond(start, ctx, params)
    {rc, params} = event_cond(ret, ctx, params)
    {where, params} = where(ast, prep, ctx, params)
    {bd_sel, from, params} = breakdown_sel(ast, ctx, where, sc, params)

    starts =
      case type do
        "first_time" ->
          "if(first >= from_ts AND first < to_ts, [(#{pidx(unit, "first")}, #{Range.bucket_sql(unit, "first")})], [])"

        "recurring" ->
          "groupUniqArrayIf((#{pidx(unit, "ts")}, #{Range.bucket_sql(unit, "ts")}), #{sc} AND ts < to_ts)"
      end

    sql = """
    WITH #{with_sql},
         least(toTimeZone(toTimeZone(to_ts, {tz:String}) + INTERVAL #{n} #{u}, 'UTC'), now_ts + toIntervalMillisecond(1)) AS ret_to
    SELECT bd, toUnixTimestamp(c) AS ts, formatDateTime(c, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS cohort,
           #{pidx(unit, "now_ts")} - #{pidx(unit, "c")} + 1 AS started, cnt
    FROM (
      SELECT bd, c, sumForEach(hits) AS cnt FROM (
        SELECT bd, st.2 AS c, #{hits(ast.retention)} AS hits
        FROM (
          SELECT #{Groups.actor(ctx)} AS u,
          minIf(ts, #{sc}) AS first,
          #{bd_sel} AS bd,
          #{starts} AS starts,
          groupBitmapStateIf(toUInt32(#{pidx(unit, "ts")}), #{rc}) AS rets
          FROM #{from}
          WHERE #{where}
            AND ts >= from_ts AND ts < ret_to AND (#{sc} OR #{rc})
          GROUP BY u
        ) ARRAY JOIN starts AS st
      )
      GROUP BY bd, c
      ORDER BY bd, c WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 #{u}
    )
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :retention,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: unit,
       timezone: prep.timezone,
       plans: [:raw]
     }}
  end

  @doc false
  # the per-user breakdown value (`''` without one) and the FROM it needs (shared with "save as cohort")
  def breakdown_sel(ast, ctx, where, sc, params) do
    {bd, from, params} = Trends.breakdown(ast.breakdown, ctx, "#{ctx.database}.events", params)
    in_range = "#{where} AND ts >= from_ts AND ts < to_ts AND #{sc}"
    bv = Trends.bd_value(bd, Trends.top_actors(ast.breakdown, ctx, bd, from, in_range))
    bd_sel = if bv == "''", do: "''", else: "argMinIf(#{bv}, ts, #{sc} AND ts < to_ts)"
    {bd_sel, from, params}
  end

  @doc false
  # column k's hit (`toUInt64` 0/1) for the cohort user `st`, as the chart counts it (shared with "save as cohort")
  def cell_hit(%{bounds: bounds, cumulative: cum}, k), do: hit(Enum.at(bounds, k), cum)

  # per column, 1 when the cohort user `st` counts: period 0 always; else a return in the column's periods
  # (cumulative: in any period from its first one on)
  defp hits(%{brackets: nil, cumulative: false, periods: n}),
    do: "arrayMap(k -> toUInt64(k = 0 OR bitmapContains(rets, toUInt32(st.1 + k))), range(#{n}))"

  defp hits(%{brackets: nil, cumulative: true, periods: n}),
    do: "arrayMap(k -> toUInt64(k = 0 OR bitmapMax(rets) >= toUInt64(st.1 + k)), range(#{n}))"

  defp hits(%{bounds: bounds, cumulative: cum}),
    do: "[" <> Enum.map_join(bounds, ", ", &hit(&1, cum)) <> "]"

  defp hit({0, _}, _), do: "toUInt64(1)"
  defp hit({lo, _}, true), do: "toUInt64(bitmapMax(rets) >= toUInt64(st.1 + #{lo}))"

  defp hit({lo, hi}, false),
    do:
      "toUInt64(bitmapCardinality(bitmapSubsetInRange(rets, toUInt32(st.1 + #{lo}), toUInt32(st.1 + #{hi}))) > 0)"

  @doc false
  # the event name and its own filters, as one predicate (shared with stickiness and lifecycle)
  def event_cond(s, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")
    {preds, params} = Enum.map_reduce(s.filters, params, &Filter.sql(&1, ctx, &2))
    {"(" <> Enum.join(["event = #{e}" | preds], " AND ") <> ")", params}
  end

  @doc false
  # env scope, bots, global and test-account filters (shared with stickiness and lifecycle)
  def where(ast, prep, ctx, params) do
    base =
      ["env_id = {env:UUID}"] ++
        if(ast.exclude_bots, do: ["is_bot = 0"], else: []) ++ Groups.actor_where(ctx)

    {preds, params} = Enum.map_reduce(ast.filters, params, &Filter.sql(&1, ctx, &2))

    {tests, params} =
      if ast.exclude_test_accounts do
        Enum.map_reduce(prep.test_filters, params, fn f, params ->
          {sql, params} = Filter.sql(f, ctx, params)
          {"NOT (#{sql})", params}
        end)
      else
        {[], params}
      end

    {Enum.join(base ++ preds ++ tests, "\n        AND "), params}
  end

  @doc false
  # integer index of the calendar period holding `x`, so "k periods later" is `+ k` in every unit
  def pidx("minute", x), do: "toInt64(intDiv(toUnixTimestamp(toDateTime(#{x})), 60))"
  def pidx("hour", x), do: "toInt64(intDiv(toUnixTimestamp(toDateTime(#{x})), 3600))"
  def pidx("day", x), do: "toInt64(toRelativeDayNum(#{x}, {tz:String}))"

  def pidx("week", x),
    do: "toInt64(intDiv(toRelativeDayNum(toStartOfWeek(#{x}, 1, {tz:String})), 7))"

  def pidx("month", x), do: "toInt64(toRelativeMonthNum(#{x}, {tz:String}))"
  def pidx("year", x), do: "toInt64(toYear(#{x}, {tz:String}))"
end
