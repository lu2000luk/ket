defmodule Ket.Query.Correlation do
  @moduledoc """
  Funnel correlation (kind `funnel_correlation`, 01 §1 "drivers"): which events, or which event/user property
  values, go with converting rather than dropping off. The funnel options (`series`, `funnel`) are the same as
  kind `funnel`, and the per-user outcome is the funnel compiler's own (`Ket.Query.Funnels.outcome/4`): a user
  who entered converted when they reached the target step (`target_step`, default the last one), otherwise
  they dropped off.

  A user has a feature when, among the events in the funnel's scope (env, bots, global and test filters):

    * `events` - they did the event between their first step and the target step (converted) or the end of
      the window from their first step (dropped off). The funnel's step and exclusion events and
      `exclude_events` are left out;
    * `properties` - for each `props` entry: scope `event`, an event in that same span had the property set to
      the value; scope `user`, the user's current property value (merged identities share one user);
    * `user_properties` ("top properties", PostHog's person-property correlation): every current user
      property of the user, over the env's `max_props` (default 50) keys set for the most users. The cost is
      bounded by the env's user-property rows of those keys; values are cut to 200 characters.

  `exclude` drops features of property types: an entry with `value` drops that value, one without it the
  whole property (for `user_properties`, entries of scope `user`).

  Per feature, with `s`/`f` the converted/dropped users that have it and `S`/`F` all of them, the odds ratio
  uses a prior count of 1 per cell so no count is ever divided by zero:
  `((s + 1) / (S - s + 1)) / ((f + 1) / (F - f + 1))`; `p` is the two-sided p-value of the log odds ratio
  (normal approximation, standard error `sqrt` of the sum of the four smoothed cells' reciprocals).
  Features with fewer than `min_users` users are dropped, then those with `p > max_p_value` (when set); the
  top `limit` by `|log odds|` are returned, ranked by `greatest(odds, 1 / odds)` (the same order; a division is
  exact on every backend, ClickHouse's `log` is not, so equal ratios tie and fall back to the feature keys).

  A `breakdown` (as in kind `funnel`: the user's attributed value, top `limit` values by entered users and
  `$other`) runs the correlation per value. `sampling` (explicit or automatic) samples the funnel and the
  feature events alike (`SAMPLE` is by `distinct_id`, so the same ids are kept); counts are scaled back up by
  the shaper.

  Output rows, per breakdown value `bd` (`''` without one): a totals row `[bd, '', '', S, F, ...]`, then
  `[bd, k1, k2, s, f, S, F, odds, p]` where `k1` is the event (`events`), the index of the `props` entry
  (`properties`) or the user property key (`user_properties`) and `k2` the property value.
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Compiled, Ctx, Filter, Funnels, Limits, Params, Prop}

  @defaults %{
    type: "events",
    props: [],
    exclude_events: [],
    min_users: 3,
    limit: 20,
    max_p_value: nil,
    target_step: nil,
    max_props: 50,
    exclude: []
  }

  @doc "Correlation-only checks; fills the `correlation` defaults and resolves the property references."
  @spec validate(Ast.t()) :: {:ok, Ast.t()} | {:error, Error.t()}
  def validate(%Ast{} = ast) do
    c = Map.merge(@defaults, Map.reject(ast.correlation || %{}, fn {_, v} -> is_nil(v) end))
    n = length(ast.series)

    cond do
      ast.compare != nil ->
        bad("funnel_correlation takes no compare")

      (msg = props_error(c)) != nil ->
        bad(msg)

      not target_ok?(c.target_step, n) ->
        bad("correlation target_step must be 1..#{n - 1}")

      true ->
        with {:ok, props} <- props(c.props),
             {:ok, ex} <- exclude(c.exclude) do
          {:ok,
           %{
             ast
             | correlation: %{c | props: props, exclude: ex, target_step: c.target_step || n - 1}
           }}
        end
    end
  end

  defp target_ok?(t, n), do: t == nil or t < n

  defp props_error(%{type: "properties", props: []}),
    do: "correlation type properties needs props"

  defp props_error(%{type: "properties"}), do: nil
  defp props_error(%{props: []}), do: nil
  defp props_error(%{type: t}), do: "correlation type #{t} takes no props"

  defp props(props) do
    Enum.reduce_while(props, {:ok, []}, fn p, {:ok, acc} ->
      case Prop.resolve(p.scope, p.prop) do
        {:ok, ref} -> {:cont, {:ok, acc ++ [%{scope: p.scope, prop: p.prop, ref: ref}]}}
        error -> {:halt, error}
      end
    end)
  end

  defp exclude(ex) do
    Enum.reduce_while(ex, {:ok, []}, fn e, {:ok, acc} ->
      case Prop.resolve(e.scope, e.prop) do
        {:ok, _} -> {:cont, {:ok, acc ++ [%{scope: e.scope, prop: e.prop, value: e[:value]}]}}
        error -> {:halt, error}
      end
    end)
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  @spec compile(Ast.t(), map, Ctx.t(), :current | :previous) :: {:ok, Compiled.t()}
  def compile(%Ast{correlation: c, funnel: f} = ast, prep, %Ctx{} = ctx, period \\ :current) do
    t = c.target_step + 1
    top = if ast.breakdown, do: ast.breakdown.limit, else: 1
    {with_sql, per_user, params} = Funnels.outcome(ast, prep, ctx, period)
    {scope, params} = Funnels.scope_where(ast, prep, ctx, params)
    {streams, params} = streams(c, ast, ctx, scope, params)
    {streams, params} = excluded(c, streams, params)
    {min, params} = Params.bind(params, c.min_users, "UInt64")

    {p_cut, params} =
      if c.max_p_value,
        do: Params.bind(params, c.max_p_value * 1.0, "Float64"),
        else: {nil, params}

    sql = """
    WITH #{with_sql}
    SELECT bd, k1, k2, s, f, cs, fs, odds, p FROM (
      SELECT *, row_number() OVER (PARTITION BY bd ORDER BY k1 = '' DESC, greatest(odds, 1 / odds) DESC, k1, k2) AS rn
      FROM (
        SELECT bd, k1, k2, s, f, cs, fs, odds,
               erfc(abs(log(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)) AS p
        FROM (
          SELECT bd, k1, k2, s, f, cs, fs, ((s + 1) / (cs - s + 1)) / ((f + 1) / (fs - f + 1)) AS odds
          FROM (
            SELECT bd, k1, k2, s, f, max(if(k1 = '', s, 0)) OVER (PARTITION BY bd) AS cs,
                   max(if(k1 = '', f, 0)) OVER (PARTITION BY bd) AS fs
            FROM (
              SELECT bd, tupleElement(feat, 1) AS k1, tupleElement(feat, 2) AS k2,
                     countIf(conv = 1) AS s, countIf(conv = 0) AS f
              FROM (
                SELECT o.u AS u, any(o.conv) AS conv, any(o.bd) AS bd,
                       arrayPushFront(groupUniqArrayIf((e.k1, e.k2),
                         e.w = 2 OR (e.w = 1 AND e.t >= o.t0 AND e.t <= o.t1)), ('', '')) AS feats
                FROM (#{streams}) AS e
                RIGHT JOIN (
                  SELECT u, if(rk <= #{top}, bd, '$other') AS bd, conv, t0, t1 FROM (
                    SELECT *, dense_rank() OVER (ORDER BY bc DESC, bd ASC) AS rk FROM (
                      SELECT u, bd, toUInt8(level >= #{t}) AS conv, times[1] AS t0,
                             if(conv = 1, times[#{t}], times[1] + #{f.window_ms}) AS t1,
                             count() OVER (PARTITION BY bd) AS bc
                      FROM (#{per_user})
                    )
                  )
                ) AS o ON e.eu = o.u
                GROUP BY u
              )
              #{Ket.Analytics.dialect().array_join("feats", "feat")}
              GROUP BY bd, k1, k2
            )
          )
          WHERE k1 = '' OR s + f >= #{min}
        )
      )
      #{if p_cut, do: "WHERE k1 = '' OR p <= #{p_cut}"}
    )
    WHERE rn <= #{c.limit + 1}
    ORDER BY bd = '$other', bd, rn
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

    {event_row(ctx, ast, scope, "toString(event)", "''", "NOT has(#{skip}, toString(event))"),
     params}
  end

  defp streams(%{type: "properties", props: props}, ast, ctx, scope, params) do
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
          {event_row(ctx, ast, scope, "'#{i}'", "toString(#{sx})", present), params}
      end)

    {Enum.join(sqls, "\nUNION ALL\n"), params}
  end

  defp streams(%{type: "user_properties", max_props: m}, _ast, ctx, _scope, params) do
    db = ctx.database

    sql = """
    SELECT eu, toUInt64(0) AS t, toUInt8(2) AS w, key AS k1, leftUTF8(toString(pv), 200) AS k2 FROM (
      SELECT #{ctx.canon_fn}(user_id) AS eu, key,
             #{Prop.latest(Prop.typed_value())} AS pv,
             #{Prop.latest("is_deleted")} AS del, #{Prop.latest("value_type")} AS vt
      FROM #{db}.user_properties
      WHERE env_id = {env:UUID} AND key IN (
        SELECT key FROM #{db}.user_properties WHERE env_id = {env:UUID}
        GROUP BY key ORDER BY #{Ket.Analytics.dialect().uniq("user_id", :approx, nil)} DESC, key ASC LIMIT #{m}
      )
      GROUP BY eu, key HAVING del = 0 AND vt != 'null'
    )
    """

    {sql, params}
  end

  # `exclude`: whole properties (by `k1`) and single values (`k1`, `k2` pairs), as bound arrays
  defp excluded(%{exclude: []}, streams, params), do: {streams, params}

  defp excluded(c, streams, params) do
    keyed = Enum.flat_map(c.exclude, &feature_key(c, &1))
    {whole, pairs} = Enum.split_with(keyed, fn {_, v} -> v == nil end)
    {w, params} = Params.bind(params, Enum.map(whole, &elem(&1, 0)), "Array(String)")
    {pk, params} = Params.bind(params, Enum.map(pairs, &elem(&1, 0)), "Array(String)")
    {pv, params} = Params.bind(params, Enum.map(pairs, &elem(&1, 1)), "Array(String)")

    {"""
     SELECT * FROM (#{streams})
     WHERE NOT has(#{w}, k1) AND NOT arrayExists((a, b) -> a = k1 AND b = k2, #{pk}, #{pv})
     """, params}
  end

  # `[{k1, value | nil}]` of an exclude entry
  defp feature_key(%{type: "user_properties"}, %{scope: "user", prop: p, value: v}), do: [{p, v}]

  defp feature_key(%{type: "properties", props: props}, e) do
    for {%{scope: s, prop: p}, i} <- Enum.with_index(props),
        s == e.scope and p == e.prop,
        do: {Integer.to_string(i), e.value}
  end

  defp feature_key(_, _), do: []

  defp event_row(ctx, ast, scope, k1, k2, cond) do
    tbl =
      if ast.sampling,
        do: Ket.Analytics.dialect().sample("#{ctx.database}.events", ast.sampling),
        else: "#{ctx.database}.events"

    """
    SELECT #{ctx.canon_fn}(user_id) AS eu, toUInt64(toUnixTimestamp64Milli(ts)) AS t, toUInt8(1) AS w,
           #{k1} AS k1, #{k2} AS k2
    FROM #{tbl}
    WHERE #{scope} AND #{cond}
    """
  end
end
