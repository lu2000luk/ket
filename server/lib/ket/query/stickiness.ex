defmodule Ket.Query.Stickiness do
  @moduledoc """
  Stickiness compiler (02 §10.3): per canonical user (`ket_canon`) the number of distinct `interval` windows
  (calendar-aligned in the timezone, 01 §4.9) with the series event inside `date_range`, then a histogram of
  users by that number, 1..N where N is the number of windows the range touches (partial edge windows count).

  One branch per series (math total, its own filters), `UNION ALL`. Each branch aggregates without `GROUP BY`,
  so it returns exactly one row even when no user matched.

  `compare`/`compare_to` run the same histogram over the earlier range. A `breakdown` (event, user or group
  scope, like trends) splits each series: per value, the actors by the number of windows in which they did the
  event with that value (an actor can count under several values); the top `limit` values by actors and
  `$other`. Then each series also returns one row with `bd = ''` that only carries N.

  Output columns: `s` (series index), `bd` (breakdown value, `''` without one), `n` (N), `ks` (window counts
  that occur) and `vs` (users per count).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Groups, Limits, Params, Range, Retention, Trends}

  @doc "Stickiness-only checks."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    checks = [
      {Enum.all?(ast.series, &(&1.math in [nil, "total"] and &1.prop in [nil, ""])),
       "stickiness series take no math or prop"},
      {Enum.all?([ast.formula, ast.sampling], &is_nil/1),
       "stickiness takes no formula or sampling"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, ast}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    unit = prep.interval
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, unit, period, params)
    {where, params} = Retention.where(ast, prep, ctx, params)

    {branches, params} =
      ast.series
      |> Enum.with_index()
      |> Enum.map_reduce(params, fn {s, i}, params ->
        {cond, params} = Retention.event_cond(s, ctx, params)
        b = ast.breakdown
        {bd, from, params} = Trends.breakdown(b, ctx, "#{ctx.database}.events", params)
        w = "#{where}\n            AND ts >= from_ts AND ts < to_ts AND #{cond}"
        bv = Trends.bd_value(bd, Trends.top_actors(b, ctx, bd, from, w))

        sql = """
          SELECT toUInt8(#{i}) AS s, bd, n_int AS n, h.1 AS ks, h.2 AS vs FROM (
            SELECT #{if b, do: "bd", else: "'' AS bd"}, #{Ket.Analytics.dialect().histogram("c")} AS h FROM (
              SELECT #{Groups.actor(ctx)} AS u, #{bv} AS bd, toUInt64(#{Ket.Analytics.dialect().uniq(Range.bucket_sql(unit, "ts"), :exact, nil)}) AS c
              FROM #{from}
              WHERE #{w}
              GROUP BY u, bd
            )
            #{if b, do: "GROUP BY bd", else: "-- one row even when no actor matched"}
          )
        """

        # with a breakdown, a series without actors has no rows: this one carries N
        sql = if b, do: sql <> "  UNION ALL SELECT toUInt8(#{i}), '', n_int, [], []\n", else: sql

        {sql, params}
      end)

    last = "to_ts - toIntervalMillisecond(1)"

    sql = """
    WITH #{with_sql},
         toUInt64(#{Retention.pidx(unit, last)} - #{Retention.pidx(unit, "from_ts")} + 1) AS n_int
    SELECT s, bd, n, ks, vs FROM (
    #{Enum.join(branches, "\n  UNION ALL\n")}
    )
    ORDER BY s, bd
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :stickiness,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: unit,
       timezone: prep.timezone,
       plans: Enum.map(ast.series, fn _ -> :raw end)
     }}
  end
end
