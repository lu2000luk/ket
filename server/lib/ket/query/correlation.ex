defmodule Ket.Query.Correlation do
  @moduledoc """
  Funnel correlation (kind `funnel_correlation`, 01 §1 "drivers"): which events, or which event/user property
  values, go with converting rather than dropping off. The funnel options (`series`, `funnel`) are the same as
  kind `funnel`, and the per-user outcome is the funnel compiler's own (`Ket.Query.Funnels.outcome/4`): a user
  who entered converted when they reached the last step, otherwise they dropped off.

  A user has a feature when, among the events in the funnel's scope (env, bots, global and test filters):

    * `events` - they did the event between their first step and their last step (converted) or the end of
      the window from their first step (dropped off). The funnel's step and exclusion events and
      `exclude_events` are left out;
    * `properties` - for each `props` entry: scope `event`, an event in that same span had the property set to
      the value; scope `user`, the user's current property value (merged identities share one user).

  Per feature, with `s`/`f` the converted/dropped users that have it and `S`/`F` all of them, the odds ratio
  uses a prior count of 1 per cell so no count is ever divided by zero:
  `((s + 1) / (S - s + 1)) / ((f + 1) / (F - f + 1))`; `p` is the two-sided p-value of the log odds ratio
  (normal approximation, standard error `sqrt` of the sum of the four smoothed cells' reciprocals).
  Features with fewer than `min_users` users are dropped; the top `limit` by `|log odds|` are returned.

  Output rows: a first totals row `['', '', S, F, ...]`, then `[k1, k2, s, f, S, F, odds, p]` where `k1` is the
  event (`events`) or the index of the `props` entry (`properties`) and `k2` the property value.
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Funnels, Limits, Params, Prop}

  @defaults %{type: "events", props: [], exclude_events: [], min_users: 3, limit: 20}

  @doc "Correlation-only checks; fills the `correlation` defaults and resolves the property references."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    c = Map.merge(@defaults, Map.reject(ast.correlation || %{}, fn {_, v} -> is_nil(v) end))

    cond do
      Enum.any?([ast.breakdown, ast.compare, ast.sampling], &(&1 != nil)) ->
        bad("funnel_correlation takes no breakdown, compare or sampling")

      c.type == "properties" and c.props == [] ->
        bad("correlation type properties needs props")

      c.type == "events" and c.props != [] ->
        bad("correlation type events takes no props")

      true ->
        with {:ok, props} <- props(c.props), do: {:ok, %{ast | correlation: %{c | props: props}}}
    end
  end

  defp props(props) do
    Enum.reduce_while(props, {:ok, []}, fn p, {:ok, acc} ->
      case Prop.resolve(p.scope, p.prop) do
        {:ok, ref} -> {:cont, {:ok, acc ++ [%{scope: p.scope, prop: p.prop, ref: ref}]}}
        error -> {:halt, error}
      end
    end)
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{correlation: c, funnel: f} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    n = length(ast.series)
    {with_sql, per_user, params} = Funnels.outcome(ast, prep, ctx, period)
    {scope, params} = Funnels.scope_where(ast, prep, ctx, params)
    {streams, params} = streams(c, ast, ctx, scope, params)
    {min, params} = Params.bind(params, c.min_users, "UInt64")

    sql = """
    WITH #{with_sql}
    SELECT k1, k2, s, f, cs, fs, odds,
           erfc(abs(log(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)) AS p
    FROM (
      SELECT k1, k2, s, f, cs, fs, ((s + 1) / (cs - s + 1)) / ((f + 1) / (fs - f + 1)) AS odds
      FROM (
        SELECT k1, k2, s, f, max(if(k1 = '', s, 0)) OVER () AS cs, max(if(k1 = '', f, 0)) OVER () AS fs
        FROM (
          SELECT tupleElement(feat, 1) AS k1, tupleElement(feat, 2) AS k2,
                 countIf(conv = 1) AS s, countIf(conv = 0) AS f
          FROM (
            SELECT o.u AS u, any(o.conv) AS conv,
                   arrayPushFront(groupUniqArrayIf((e.k1, e.k2),
                     e.w = 2 OR (e.w = 1 AND e.t >= o.t0 AND e.t <= o.t1)), ('', '')) AS feats
            FROM (#{streams}) AS e
            RIGHT JOIN (
              SELECT u, toUInt8(level = #{n}) AS conv, times[1] AS t0,
                     if(conv = 1, times[#{n}], times[1] + #{f.window_ms}) AS t1
              FROM (#{per_user})
            ) AS o ON e.eu = o.u
            GROUP BY u
          )
          ARRAY JOIN feats AS feat
          GROUP BY k1, k2
        )
      )
      WHERE k1 = '' OR s + f >= #{min}
    )
    ORDER BY k1 = '' DESC, abs(log(odds)) DESC, k1, k2
    LIMIT #{c.limit + 1}
    """

    comment = Jason.encode!(%{env_id: ctx.env_id, op: ctx.op, request_id: ctx.request_id})

    {:ok,
     %Compiled{
       kind: :funnel_correlation,
       sql: sql,
       params: params.map,
       settings: Limits.settings(ctx.limits, comment),
       period: period,
       interval: prep.interval,
       timezone: prep.timezone,
       plans: [:raw]
     }}
  end

  # feature rows `(eu, t, w, k1, k2)`: `w` 1 = an event at ms `t`, 2 = a user property (no time)
  defp streams(%{type: "events"} = c, ast, ctx, scope, params) do
    skip = Enum.map(ast.series ++ ast.funnel.exclusions, & &1.event) ++ c.exclude_events
    {skip, params} = Params.bind(params, Enum.uniq(skip), "Array(String)")

    {event_row(ctx, scope, "toString(event)", "''", "NOT has(#{skip}, toString(event))"), params}
  end

  defp streams(%{type: "properties", props: props}, _ast, ctx, scope, params) do
    {sqls, params} =
      props
      |> Enum.with_index()
      |> Enum.map_reduce(params, fn
        {%{scope: "user", prop: prop}, i}, params ->
          {sub, params} = Filter.user_prop_sql(ctx, params, prop, "eu", "pv")

          {"SELECT eu, toUInt64(0) AS t, toUInt8(2) AS w, '#{i}' AS k1, toString(pv) AS k2 FROM (#{sub})",
           params}

        {%{ref: ref}, i}, params ->
          {sx, present, _} = Prop.exprs(ref)
          {event_row(ctx, scope, "'#{i}'", "toString(#{sx})", present), params}
      end)

    {Enum.join(sqls, "\nUNION ALL\n"), params}
  end

  defp event_row(ctx, scope, k1, k2, cond) do
    """
    SELECT #{ctx.canon_fn}(user_id) AS eu, toUInt64(toUnixTimestamp64Milli(ts)) AS t, toUInt8(1) AS w,
           #{k1} AS k1, #{k2} AS k2
    FROM #{ctx.database}.events
    WHERE #{scope} AND #{cond}
    """
  end
end
