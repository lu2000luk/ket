defmodule Ket.Query.Trends do
  @moduledoc """
  Trends compiler (02 §10.3): one statement for all series of an insight, a `UNION ALL` of one branch per
  series, then `ORDER BY ... WITH FILL` so every bucket of the range exists for every series and breakdown value.

  Every branch is scoped by `env_id = {env:UUID}`; event names, property values and ids are bound params; the
  only identifiers that reach the text are the database and canonical-id function names (validated by
  `Ket.Query.Ctx`), promoted column names (a fixed list) and whitelisted JSON keys (`Ket.Query.Prop`).

  Maths beyond 02 §10.2 (designed like the mature products, PostHog "count per user" and "first time"):

    * `per_user_avg|min|max|median|p90|p95|p99`: per bucket, each actor's event count (or, with `prop`, the
      sum of that numeric property, missing values as 0), then that aggregate over the actors;
    * `first_time`: actors whose first-ever matching event (series filters apply) is in the bucket. It reads
      the series event's whole history before `to` (pruned by the `(env, event)` sort key), not only the
      range; a breakdown value is the one of that first event;
    * `p75` of a numeric property, like the other percentiles.

  Stickiness ratios (DAU/MAU) are a formula over two series: `dau` and `mau` of one event, `A / B`.

  Display options (`trends: %{display, smoothing}`) are applied by `Ket.Insights.Trends` after the query;
  `display: "cumulative"` with `unique_users` or `dau` instead counts each actor in the first bucket it is
  active in (per breakdown value), so the running total is the distinct actors so far.

  Output columns: `s` (series index), `bd` (breakdown value, `''` without breakdown), `ts` (bucket start,
  epoch seconds), `bucket` (local ISO 8601 with offset) and `v` (Float64, NULL for an empty bucket of a
  property aggregate).
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Groups, Limits, Params, Plan, Prop, Range}

  @zero_uuid "toUUID('00000000-0000-0000-0000-000000000000')"
  @quantiles %{
    "median" => "0.5",
    "p75" => "0.75",
    "p90" => "0.9",
    "p95" => "0.95",
    "p99" => "0.99"
  }
  @per_user %{
    "per_user_avg" => "avg(c)",
    "per_user_min" => "min(c)",
    "per_user_max" => "max(c)",
    "per_user_median" => "quantile(0.5)(c)",
    "per_user_p90" => "quantile(0.9)(c)",
    "per_user_p95" => "quantile(0.95)(c)",
    "per_user_p99" => "quantile(0.99)(c)"
  }
  @cumulative_maths ~w(total sum unique_users dau first_time)

  @doc "Trends-only checks; fills the `trends` display defaults."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    t = ast.trends || %{}
    display = t[:display] || "linear"

    if display == "cumulative" and
         Enum.any?(ast.series, &((&1.math || "total") not in @cumulative_maths)),
       do:
         {:error,
          Error.new(
            :invalid_input,
            "cumulative display takes math #{Enum.join(@cumulative_maths, ", ")}"
          )},
       else: {:ok, %{ast | trends: %{display: display, smoothing: t[:smoothing] || 1}}}
  end

  @doc false
  def cumulative?(%{trends: %{display: "cumulative"}}), do: true
  def cumulative?(_), do: false

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    params = Params.new(ctx.env_id, prep.timezone, ctx.now)
    {with_sql, params} = Range.with_sql(prep.range, prep.interval, period, params)

    {branches, plans, params} =
      ast.series
      |> Enum.with_index()
      |> Enum.reduce({[], [], params}, fn {s, i}, {bs, ps, params} ->
        plan = Plan.choose(s, ast, prep, ctx)
        {sql, params} = branch(plan, s, i, ast, prep, ctx, params)
        {[sql | bs], [plan | ps], params}
      end)

    u = Range.interval_sql(prep.interval)

    sql = """
    WITH #{with_sql}
    SELECT s, bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, v
    FROM (
    #{d().fill("  SELECT s, bd, b, v FROM (\n#{branches |> Enum.reverse() |> Enum.join("\n  UNION ALL\n")}\n  )", [{"s", "toUInt8(0)"}, {"bd", "''"}], "b", u, [{"v", "NULL"}], "\n  ")}
    )
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :trends,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: prep.interval,
       timezone: prep.timezone,
       plans: Enum.reverse(plans)
     }}
  end

  # ---- rollup branch ----

  defp branch(:rollup, s, i, _ast, prep, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")

    agg =
      if s.math == "total",
        do: "toNullable(toFloat64(sum(count)))",
        else: "toNullable(toFloat64(#{d().merge(:uniq, "users")}))"

    sql = """
      SELECT toUInt8(#{i}) AS s, '' AS bd, #{Range.bucket_sql(prep.interval, "hour")} AS b, #{agg} AS v
      FROM #{ctx.database}.event_hourly
      WHERE env_id = {env:UUID} AND event = #{e} AND hour >= from_ts AND hour < to_ts
      GROUP BY b
    """

    {sql, params}
  end

  # ---- raw branches ----

  defp branch(:raw, s, i, ast, prep, ctx, params) do
    {e, params} = Params.bind(params, s.event, "String")
    {where, params} = where(s, e, ast, prep, ctx, params)
    {bd, from, params} = breakdown(ast.breakdown, ctx, sample_tbl(ctx, ast), params)

    src = {bd, from, where}

    cond do
      s.math in ~w(wau mau) ->
        rolling(s, i, ast, ctx, bd, from, where, params)

      s.math == "first_time" ->
        first_time(i, ast, prep, ctx, src, params)

      s.math in ~w(unique_users dau) and cumulative?(ast) ->
        first_active(s, i, ast, prep, ctx, src, params)

      is_map_key(@per_user, s.math) ->
        per_user(s, i, ast, prep, ctx, src, params)

      true ->
        plain(s, i, ast, prep, ctx, src, params)
    end
  end

  defp plain(s, i, ast, prep, ctx, {bd, from, where}, params) do
    {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)
    {agg, params} = agg(s, ast, ctx, params)
    bd_sql = bd_value(bd, top)

    sql = """
      SELECT toUInt8(#{i}) AS s, #{bd_sql} AS bd, #{Range.bucket_sql(prep.interval, "ts")} AS b, #{agg} AS v
      FROM #{from}
      WHERE #{where}
      GROUP BY bd, b
    """

    {sql, params}
  end

  defp where(s, e, ast, prep, ctx, params) do
    base = ["env_id = {env:UUID}", "event = #{e}", "ts >= from_ts", "ts < to_ts"]

    base =
      case s.math do
        m when m in ~w(wau mau) -> List.replace_at(base, 2, "ts >= #{lookback(s.math)}")
        # first-ever activity: no lower bound
        "first_time" -> List.delete_at(base, 2)
        _ -> base
      end

    base = if ast.exclude_bots, do: base ++ ["is_bot = 0"], else: base
    base = base ++ Groups.actor_where(ctx)

    {preds, params} =
      Enum.map_reduce(s.filters ++ ast.filters, params, fn f, params ->
        Filter.sql(f, ctx, params)
      end)

    {tests, params} =
      if ast.exclude_test_accounts do
        Enum.map_reduce(prep.test_filters, params, fn f, params ->
          {sql, params} = Filter.sql(f, ctx, params)
          {"NOT (#{sql})", params}
        end)
      else
        {[], params}
      end

    {Enum.join(base ++ preds ++ tests, "\n    AND "), params}
  end

  defp lookback(math) do
    n = if math == "wau", do: 6, else: 29
    # from local midnight: a `from` with a time of day still gets the first bucket's whole window
    "subtractDays(#{d().start_of_day("from_ts")}, #{n})"
  end

  @doc false
  # {string expression for the breakdown value (`''` = none), FROM clause (with a JOIN for user scope), params};
  # shared with stickiness, retention and lifecycle
  def breakdown(nil, _ctx, tbl, params), do: {"''", tbl, params}

  def breakdown(%{scope: "user", prop: prop}, ctx, tbl, params) do
    {sub, params} = Filter.user_prop_sql(ctx, params, prop, "ub_u", "ub_sx")
    from = "#{tbl} LEFT JOIN (#{sub}) AS ub ON #{ctx.canon_fn}(user_id) = ub.ub_u"
    {"ifNull(ub.ub_sx, '')", from, params}
  end

  def breakdown(%{scope: "group", group_type: t, prop: prop}, ctx, tbl, params)
      when is_binary(t) do
    i = Groups.index!(ctx, t)
    {sub, params} = Groups.prop_sql(ctx, params, i, prop, "gb_g", "gb_sx")
    from = "#{tbl} LEFT JOIN (#{sub}) AS gb ON group_#{i} = gb.gb_g"
    {"ifNull(gb.gb_sx, '')", from, params}
  end

  def breakdown(%{scope: scope, prop: prop}, _ctx, tbl, params) do
    {:ok, ref} = Prop.resolve(scope, prop)
    {sx, _, _} = Prop.exprs(ref)
    {sx, tbl, params}
  end

  @doc false
  def sample_tbl(ctx, %{sampling: nil}), do: "#{ctx.database}.events"
  def sample_tbl(ctx, %{sampling: f}), do: d().sample("#{ctx.database}.events", f)

  defp none(raw), do: "if(#{raw} = '', '$none', #{raw})"

  # phase 1 of the two-phase top-N: the best `limit` values over the whole range, as a subquery
  defp top_n(nil, _s, _ctx, _bd, _from, _where, params), do: {nil, params}

  defp top_n(b, s, ctx, bd, from, where, params) do
    {agg, params} = rank_agg(s, ctx, params)

    sql = """
    SELECT #{none(bd)} AS bdv FROM #{from} WHERE #{where}
        GROUP BY bdv ORDER BY #{agg} DESC NULLS LAST, bdv ASC LIMIT #{b.limit}
    """

    {sql, params}
  end

  @doc false
  # the final breakdown value of an event row: `$none` when missing, `$other` outside the top values
  def bd_value("''", nil), do: "''"
  def bd_value(bd, nil), do: none(bd)
  def bd_value(bd, top), do: "if(#{none(bd)} IN (#{top}), #{none(bd)}, '$other')"

  @doc false
  # phase 1 of the top-N by unique actors (stickiness, retention, lifecycle): the best `limit` values
  def top_actors(nil, _ctx, _bd, _from, _where), do: nil

  def top_actors(b, ctx, bd, from, where) do
    """
    SELECT #{none(bd)} AS bdv FROM #{from} WHERE #{where}
        GROUP BY bdv ORDER BY #{uniq(canon(ctx))} DESC, bdv ASC LIMIT #{b.limit}
    """
  end

  # ---- aggregates ----

  # Every aggregate is Nullable(Float64), so WITH FILL pads empty buckets with NULL for all series alike
  # and the shaper decides (0 for counting maths, nil for the rest).
  defp agg(s, ast, ctx, params) do
    {sql, params} = agg_sql(s, ast, ctx, params)
    {"toNullable(#{sql})", params}
  end

  defp agg_sql(s, ast, ctx, params) do
    scale = if ast.sampling, do: " * #{1 / ast.sampling}", else: ""

    case s.math do
      "total" ->
        {"toFloat64(count())#{scale}", params}

      m when m in ~w(unique_users dau) ->
        {"toFloat64(#{uniq(canon(ctx))})", params}

      "unique_sessions" ->
        {"toFloat64(#{d().uniq("session_id", :approx, "session_id != #{@zero_uuid}")})", params}

      m when is_map_key(@per_user, m) ->
        {"toFloat64(#{per_user_val(s)}) / #{uniq(canon(ctx))}", params}

      "sum" ->
        {"toFloat64(sum(#{nx(s)}))#{scale}", params}

      m when m in ~w(avg min max) ->
        {"toFloat64(#{m}(#{nx(s)}))", params}

      m when is_map_key(@quantiles, m) ->
        {"toFloat64(quantile(#{@quantiles[m]})(#{nx(s)}))", params}
    end
  end

  # what the top-N ranks by: the series' own aggregate; rolling uniques rank by uniques over the range;
  # per-user maths by the per-user average over the range
  defp rank_agg(%{math: m} = s, ctx, params) do
    if m in ~w(wau mau),
      do: {uniq(canon(ctx)), params},
      else: agg(s, %{sampling: nil}, ctx, params)
  end

  # the counted actor: canonical user, or a group key with `aggregation_group_type`
  defp canon(ctx), do: Groups.actor(ctx)

  defp d, do: Ket.Analytics.dialect()
  defp uniq(x), do: d().uniq(x, :approx, nil)

  defp per_user_val(%{prop: p}) when p in [nil, ""], do: "count()"
  defp per_user_val(s), do: "sum(ifNull(#{nx(s)}, 0))"

  # ---- count per actor: the per-bucket aggregate of each actor's count (or property sum) ----

  defp per_user(s, i, ast, prep, ctx, {bd, from, where}, params) do
    {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)

    sql = """
      SELECT toUInt8(#{i}) AS s, bd, b, toNullable(toFloat64(#{@per_user[s.math]})) AS v FROM (
        SELECT #{bd_value(bd, top)} AS bd, #{Range.bucket_sql(prep.interval, "ts")} AS b, #{canon(ctx)} AS u,
               toFloat64(#{per_user_val(s)}) AS c
        FROM #{from}
        WHERE #{where}
        GROUP BY bd, b, u
      )
      GROUP BY bd, b
    """

    {sql, params}
  end

  # ---- first-time actors: first-ever matching event in the bucket ----

  defp first_time(i, ast, prep, ctx, {bd, from, where}, params) do
    bv = if bd == "''", do: "''", else: none(d().arg_min(bd, "ts", nil))

    sql = """
      SELECT toUInt8(#{i}) AS s, #{fold_ranked(ast.breakdown)} AS bd, #{Range.bucket_sql(prep.interval, "first")} AS b,
             toNullable(toFloat64(count())) AS v
      FROM (
        SELECT u, first, bv, dense_rank() OVER (ORDER BY bc DESC, bv ASC) AS rk FROM (
          SELECT u, first, bv, count() OVER (PARTITION BY bv) AS bc FROM (
            SELECT #{canon(ctx)} AS u, min(ts) AS first, #{bv} AS bv
            FROM #{from}
            WHERE #{where}
            GROUP BY u
            HAVING first >= from_ts
          )
        )
      )
      GROUP BY bd, b
    """

    {sql, params}
  end

  defp fold_ranked(nil), do: "bv"
  defp fold_ranked(b), do: "if(rk <= #{b.limit}, bv, '$other')"

  # ---- cumulative uniques: each actor once, in the first bucket it is active in (per breakdown value) ----

  defp first_active(s, i, ast, prep, ctx, {bd, from, where}, params) do
    {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)

    sql = """
      SELECT toUInt8(#{i}) AS s, bd, #{Range.bucket_sql(prep.interval, "first")} AS b,
             toNullable(toFloat64(count())) AS v
      FROM (
        SELECT #{bd_value(bd, top)} AS bd, #{canon(ctx)} AS u, min(ts) AS first
        FROM #{from}
        WHERE #{where}
        GROUP BY bd, u
      )
      GROUP BY bd, b
    """

    {sql, params}
  end

  defp nx(s) do
    {:ok, ref} = Prop.resolve("event", s.prop)
    {_, _, nx} = Prop.exprs(ref)
    nx
  end

  # ---- rolling uniques (wau, mau): users active in the trailing N days, per day ----

  defp rolling(s, i, ast, ctx, bd, from, where, params) do
    n = if s.math == "wau", do: 7, else: 30
    {top, params} = top_n(ast.breakdown, s, ctx, bd, from, where, params)

    sql = """
      SELECT toUInt8(#{i}) AS s, bd, toDateTime(dd, {tz:String}) AS b, toNullable(toFloat64(#{uniq("u")})) AS v
      FROM (
        SELECT bd, u, #{d().date_add_days("d", "k")} AS dd
        FROM (
          SELECT toDate(ts, {tz:String}) AS d, #{canon(ctx)} AS u, #{bd_value(bd, top)} AS bd
          FROM #{from}
          WHERE #{where}
          GROUP BY d, u, bd
        ) #{d().array_join("range(#{n})", "k")}
      )
      WHERE dd >= #{d().local_date("from_fill")} AND toDateTime(dd, {tz:String}) < to_ts
      GROUP BY bd, dd
    """

    {sql, params}
  end
end
