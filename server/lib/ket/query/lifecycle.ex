defmodule Ket.Query.Lifecycle do
  @moduledoc """
  Lifecycle compiler (02 §10.3). One series (the activity event, math total, its own filters); per `interval`
  window of the range (calendar-aligned in the timezone, 01 §4.9) each canonical user (`ket_canon`) active in
  the window is:

    * `new`: their first-ever activity (`users.first_seen`, any event) is in this window;
    * `returning`: active in the previous window;
    * `resurrecting`: not active in the previous window, seen before;

  and a user active in the previous window but not in this one is `dormant`.

  Cost: events are read from one window before the range (so the first window has a previous one), never the
  env's whole history. First-ever activity comes from the `users` aggregate (one row per pre-merge user id of
  the env, `min(first_seen)` per canonical user), so it costs the env's user count, not its event count.
  `users` holds non-bot users only: with `exclude_bots: false` a bot's first activity is its first event read.

  `compare`/`compare_to` classify the earlier range the same way. A `breakdown` takes scope `user` only (an
  event property would change between a user's windows, and `dormant` has no event): each user's current
  property value, the top `limit` values by active users and `$other`.

  Output columns: `bd` (breakdown value, `''` without one), `ts` (window start, epoch seconds), `bucket`
  (local ISO 8601), `c_new`, `c_ret`
  (returning), `c_res` (resurrecting), `c_dor` (dormant, positive here) and `running` (1 for the window holding `now`,
  still in progress: its `dormant` count can still shrink).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Limits, Params, Range, Retention, Trends}

  @doc "Lifecycle-only checks."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    checks = [
      {length(ast.series) == 1, "lifecycle takes exactly one series"},
      {Enum.all?(ast.series, &(&1.math in [nil, "total"] and &1.prop in [nil, ""])),
       "lifecycle series take no math or prop"},
      {Enum.all?([ast.formula, ast.sampling], &is_nil/1),
       "lifecycle takes no formula or sampling"},
      {ast.breakdown == nil or ast.breakdown.scope == "user",
       "lifecycle takes a breakdown of scope user only"}
    ]

    case Enum.find(checks, &(not elem(&1, 0))) do
      nil -> {:ok, ast}
      {_, msg} -> {:error, Error.new(:invalid_input, msg)}
    end
  end

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    unit = prep.interval
    u = Range.interval_sql(unit)
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, unit, period, params)
    {where, params} = Retention.where(ast, prep, ctx, params)
    {cond, params} = Retention.event_cond(hd(ast.series), ctx, params)
    {bd, from, params} = Trends.breakdown(ast.breakdown, ctx, "#{ctx.database}.events", params)
    w = "#{where}\n              AND ts >= read_from AND ts < to_ts AND #{cond}"
    in_range = "#{where} AND ts >= from_ts AND ts < to_ts AND #{cond}"
    bv = Trends.bd_value(bd, Trends.top_actors(ast.breakdown, ctx, bd, from, in_range))

    # interval arithmetic in the timezone keeps local midnight across DST; arrays and tuples drop the
    # column timezone, so it is set again before every step
    local = "toTimeZone(x, {tz:String})"
    prev = Range.bucket_sql(unit, Ket.Analytics.dialect().shift_local(local, "-", 1, u))
    next = Range.bucket_sql(unit, Ket.Analytics.dialect().shift_local(local, "+", 1, u))

    body = """
      SELECT bd, toTimeZone(st.1, {tz:String}) AS b, countIf(st.2 = 1) AS c_new, countIf(st.2 = 2) AS c_ret,
             countIf(st.2 = 3) AS c_res, countIf(st.2 = 4) AS c_dor
      FROM (
        SELECT bd, arrayConcat(
                 arrayMap(x -> (x, if(x = fb, 1, if(has(bs, #{prev}), 2, 3))),
                          arrayFilter(x -> x >= from_fill, bs)),
                 arrayMap(x -> (#{next}, 4),
                          arrayFilter(x -> #{next} >= from_fill AND #{next} < to_ts AND NOT has(bs, #{next}), bs))
               ) AS sts
        FROM (
          SELECT u, groupUniqArrayArray(ab) AS bs, #{Range.bucket_sql(unit, "min(first)")} AS fb,
                 anyIf(bd0, bd0 != '') AS bd
          FROM (
            SELECT #{ctx.canon_fn}(user_id) AS u, groupUniqArray(#{Range.bucket_sql(unit, "ts")}) AS ab,
                   min(ts) AS first, any(#{bv}) AS bd0
            FROM #{from}
            WHERE #{w}
            GROUP BY u
            UNION ALL
            -- the typed empty array keeps both branches' columns the same type
            SELECT #{ctx.canon_fn}(user_id) AS u, groupUniqArrayIf(#{Range.bucket_sql(unit, "first_seen")}, 0) AS ab,
                   min(first_seen) AS first, '' AS bd0
            FROM #{ctx.database}.users
            WHERE env_id = {env:UUID} AND first_seen < to_ts
            GROUP BY u
          )
          GROUP BY u
          HAVING notEmpty(bs)
        )
      )
      #{Ket.Analytics.dialect().array_join("sts", "st")}
      GROUP BY bd, b\
    """

    counts = for c <- ~w(c_new c_ret c_res c_dor), do: {c, "toUInt64(0)"}

    sql = """
    WITH #{with_sql},
         #{Ket.Analytics.dialect().shift_local("from_fill", "-", 1, u)} AS read_from,
         #{Range.bucket_sql(unit, "now_ts")} AS run_b
    SELECT bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
           c_new, c_ret, c_res, c_dor, toUInt8(b = run_b) AS running
    FROM (
    #{Ket.Analytics.dialect().fill(body, [{"bd", "''"}], "b", u, counts, "\n  ")}
    )
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :lifecycle,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: unit,
       timezone: prep.timezone,
       plans: [:raw]
     }}
  end
end
