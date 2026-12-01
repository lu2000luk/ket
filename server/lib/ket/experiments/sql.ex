defmodule Ket.Experiments.SQL do
  @moduledoc """
  The ClickHouse side of experiment analysis (05 §8.3): sufficient statistics per variant, never per-unit rows.

  `exposed` (every statement): per canonical user with a resolved id, the variant and time of the first exposure
  through the experiment's rule (`flag_exposures` rows with its `experiment_id`) in the analysis window
  `[start, end)`; units exposed to more than one variant are excluded and counted (`exposures/2`).

  Per unit (`metric/5`), events of the metric's event(s) (bots excluded, the definition's filters applied) are
  joined on the canonical user id: `y` counts what happened in `[first_ts, first_ts + window_hours)` (or until the
  window end when the window is null), the CUPED covariate `x` the same metric in the `cuped_days` before the first
  exposure; ratio metrics put the denominator in `x`. Per variant: `n, Σy, Σy², Σx, Σx², Σxy` and `x_pos` (units
  with x > 0). Conversions are `y > 0`, funnels `windowFunnel` over the steps after exposure, and quantile metrics
  the rank-interpolated quantile of the per-unit values with its interval at `q ± 1.96·√(q(1 − q)/n)`. A metric with
  `winsorize_pct` caps `y` at that quantile of the pooled per-unit values (one more statement).

  Guarded rollouts (05 §5.2): a window with `rule` instead of `experiment` groups the flag's exposures through that
  rule (`rule_id` = the rule: variant `treatment`) and its fall-through (`$fallthrough:<rule>`: `control`), and
  `builtin/3` computes the built-in guard metrics `$crash_rate` (units with a crash in `crash_occurrences` after
  their first exposure) and `$ai_error_rate` (per unit errored ÷ all `ai_requests` after it, a ratio).

  Behavior policies (05 §8.6.5): a window with `policy: %{rules, distance}` groups the primary flag's exposures
  through the policy's rules by arm: `explore` (rule `<rule>#explore`), `holdout` (detail `POLICY_HOLDOUT`) and
  `policy` (`POLICY`, `POLICY_LEARNING`: the exploit bucket, personalized or not yet); `POLICY_OFF` (excluded,
  paused, halted) is in no arm. The built-in metric `$policy_distance` (`{"builtin": "policy_distance"}`) is per
  unit `Σ_k (a_k v_k² − 2 b_k v_k) + c` over the user's current vector in the policy model's space model
  (`distance`: `space`, `model_version`, `a`, `b`, `c`); units without such a vector are left out.

  shortcut: quantile metrics sort each variant's per-unit values in ClickHouse (`groupArray`); switch to a
  `quantileExact` pass per variant when experiments reach tens of millions of units.
  """
  alias Ket.Error
  alias Ket.Experiments.{Definition, Metric}
  alias Ket.Query.{Executor, Filter, Params, Prop}

  @settings [max_execution_time: 120, join_algorithm: "grace_hash"]
  @timeout 130_000
  @z975 1.959963984540054
  @zero_uuid "toUUID('00000000-0000-0000-0000-000000000000')"

  @type ctx :: %{q: Ket.Query.Ctx.t(), conn: term()}
  @type window :: %{
          required(:flag_key) => String.t(),
          optional(:experiment) => String.t(),
          optional(:rule) => String.t(),
          optional(:policy) => %{rules: [String.t()], distance: map() | nil} | nil,
          required(:start) => DateTime.t(),
          required(:end) => DateTime.t(),
          required(:cuped_days) => pos_integer(),
          required(:window_hours) => pos_integer() | nil
        }
  @doc "Exposed units per variant (single-variant units) and the multi-exposed count: `{%{variant => n}, multi}`."
  @spec exposures(ctx, window) :: {:ok, {map, non_neg_integer}} | {:error, Error.t()}
  def exposures(ctx, w) do
    {exposed, p} = exposed(ctx.q, params(ctx), w, false)

    sql = """
    SELECT if(nv = 1, variant, '') AS v, count() AS n FROM (#{exposed}) GROUP BY v
    """

    with {:ok, rows} <- query(ctx, sql, p) do
      {multi, single} = Enum.split_with(rows, &(hd(&1) == ""))
      {:ok, {Map.new(single, fn [v, n] -> {v, n} end), Enum.sum(Enum.map(multi, &List.last/1))}}
    end
  end

  @doc """
  The per-variant sufficient statistics of a metric (`Ket.Experiments.Stats` variant rows); `units` (the
  `exposures/2` counts) sizes the quantile intervals. `cuped?` turns the covariate on for conversion and mean
  metrics.
  """
  @spec metric(ctx, window, Metric.t(), map, boolean) :: {:ok, [map]} | {:error, Error.t()}
  def metric(ctx, w, %Metric{definition: %{"builtin" => "policy_distance"}}, _units, _cuped?),
    do: policy_distance(ctx, w)

  def metric(ctx, w, %Metric{} = m, _units, cuped?) do
    d = m.definition
    cuped? = cuped? and d["kind"] in ["conversion", "mean"] and d["agg"] != "avg"
    w = %{w | window_hours: w.window_hours || d["window_hours"]}
    {exposed, p} = exposed(ctx.q, params(ctx), w, true)

    with {:ok, unit_sql, p} <- per_unit(ctx.q, p, w, d, cuped?),
         {:ok, cap, p} <- cap(ctx, exposed, unit_sql, p, m) do
      yv = if cap, do: "least(y, #{lit(cap)})", else: "y"
      run_stats(ctx, d, exposed, unit_sql, yv, p)
    end
  end

  @doc "Population statistics of a metric over `[from, to)` (every unit with an event then), for power: one row."
  @spec baseline(ctx, Metric.t(), DateTime.t(), DateTime.t()) :: {:ok, map} | {:error, Error.t()}
  def baseline(ctx, %Metric{} = m, from, to) do
    p = params(ctx)
    {s, p} = Params.bind(p, ms(from), "Int64")
    {e, p} = Params.bind(p, ms(to), "Int64")
    q = ctx.q

    exposed = """
    SELECT #{q.canon_fn}(user_id) AS u, '' AS variant, fromUnixTimestamp64Milli(#{s}) AS first_ts
    FROM #{q.database}.events
    WHERE env_id = {env:UUID} AND is_bot = 0 AND user_id != #{@zero_uuid}
      AND ts >= fromUnixTimestamp64Milli(#{s}) AND ts < fromUnixTimestamp64Milli(#{e})
    GROUP BY u
    """

    hours = max(1, div(DateTime.diff(to, from), 3600))
    d = Map.put(m.definition, "window_hours", hours)
    d = if d["kind"] == "quantile", do: Map.put(d, "kind", "mean"), else: d
    w = %{start: from, end: to, cuped_days: 1, window_hours: hours}

    with {:ok, unit_sql, p} <- per_unit(q, p, w, d, false),
         {:ok, rows} <- run_stats(ctx, d, exposed, unit_sql, "y", p) do
      {:ok,
       List.first(rows) ||
         %{variant: "", n: 0, sum_y: 0.0, sum_y2: 0.0, sum_x: 0.0, sum_x2: 0.0, sum_xy: 0.0}}
    end
  end

  defp params(ctx), do: Params.new(ctx.q.env_id, "UTC", ctx.q.now)

  # ---- exposed ----

  defp exposed(q, p, w, single?) do
    {flag, p} = Params.bind(p, w.flag_key, "String")
    {match, var, p} = exposure_group(p, w)
    {s, p} = Params.bind(p, ms(w.start), "Int64")
    {e, p} = Params.bind(p, ms(w.end), "Int64")

    sql = """
    SELECT u, argMin(var, f) AS variant, min(f) AS first_ts, uniqExact(var) AS nv
    FROM (
      SELECT #{q.canon_fn}(user_id) AS u, #{var} AS var, min(first_ts) AS f
      FROM #{q.database}.flag_exposures
      WHERE env_id = {env:UUID} AND flag_key = #{flag} AND #{match}
        AND user_id != #{@zero_uuid}
        AND day >= toDate(fromUnixTimestamp64Milli(#{s})) AND day <= toDate(fromUnixTimestamp64Milli(#{e}))
      GROUP BY u, var
      HAVING f >= fromUnixTimestamp64Milli(#{s}) AND f < fromUnixTimestamp64Milli(#{e})
    )
    GROUP BY u#{if single?, do: " HAVING nv = 1", else: ""}
    """

    {sql, p}
  end

  # an experiment's arms are its variants; a guarded rule's are its rollout (treatment) and fall-through (control)
  defp exposure_group(p, %{rule: rule}) when is_binary(rule) do
    {r, p} = Params.bind(p, rule, "String")
    {fr, p} = Params.bind(p, "$fallthrough:" <> rule, "String")
    {"rule_id IN (#{r}, #{fr})", "if(rule_id = #{r}, 'treatment', 'control')", p}
  end

  # a policy's arms by its bucket (see the moduledoc)
  defp exposure_group(p, %{policy: %{rules: rules}}) do
    {r, p} = Params.bind(p, rules ++ Enum.map(rules, &(&1 <> "#explore")), "Array(String)")

    {"has(#{r}, rule_id) AND (endsWith(rule_id, '#explore') OR " <>
       "reason_detail IN ('POLICY', 'POLICY_LEARNING', 'POLICY_HOLDOUT'))",
     "multiIf(endsWith(rule_id, '#explore'), 'explore', reason_detail = 'POLICY_HOLDOUT', 'holdout', 'policy')",
     p}
  end

  defp exposure_group(p, w) do
    {exp, p} = Params.bind(p, w.experiment, "UUID")
    {"experiment_id = #{exp}", "variant", p}
  end

  @doc """
  Per-arm sufficient statistics of a built-in guard metric (05 §5.2) for a guarded rule's window: `"$crash_rate"`
  (binomial: a crash after the first exposure, until the window end) or `"$ai_error_rate"` (ratio: errored
  `ai_requests` in `y`, all in `x`, after the first exposure).
  """
  @spec builtin(ctx, window, String.t()) :: {:ok, [map]} | {:error, Error.t()}
  def builtin(ctx, w, metric) when metric in ["$crash_rate", "$ai_error_rate"] do
    q = ctx.q
    {exposed, p} = exposed(q, params(ctx), w, true)
    {s, p} = Params.bind(p, ms(w.start), "Int64")
    {e, p} = Params.bind(p, ms(w.end), "Int64")
    after_exposure = "ev.ts >= e.first_ts AND ev.ts < fromUnixTimestamp64Milli(#{e})"

    {table, cols, y, x} =
      case metric do
        "$crash_rate" ->
          {"crash_occurrences", "1 AS c0", "toFloat64(countIf(c0 = 1 AND #{after_exposure}) > 0)",
           "0.0"}

        "$ai_error_rate" ->
          {"ai_requests", "toUInt8(status IN ('error', 'upstream_aborted')) AS c0, 1 AS c1",
           "toFloat64(countIf(c0 = 1 AND #{after_exposure}))",
           "toFloat64(countIf(c1 = 1 AND #{after_exposure}))"}
      end

    unit_sql = """
    SELECT e.u AS u, e.variant AS variant, #{y} AS y, #{x} AS x
    FROM exposed AS e
    LEFT JOIN (
      SELECT #{q.canon_fn}(user_id) AS u, ts, #{cols}
      FROM #{q.database}.#{table}
      WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli(#{s})
        AND ts < fromUnixTimestamp64Milli(#{e})
    ) AS ev ON ev.u = e.u
    GROUP BY e.u, e.variant
    """

    run_stats(ctx, %{"kind" => "builtin"}, exposed, unit_sql, "y", p)
  end

  # `$policy_distance` (05 §8.6.5): the policy's target distance of each unit's current vector
  defp policy_distance(ctx, %{policy: %{distance: %{a: [_ | _] = a} = d}} = w) do
    q = ctx.q
    {exposed, p} = exposed(q, params(ctx), w, true)
    {sp, p} = Params.bind(p, d.space, "UUID")
    {mv, p} = Params.bind(p, d.model_version, "UInt64")
    {av, p} = Params.bind(p, Enum.map(a, &(&1 * 1.0)), "Array(Float64)")
    {bv, p} = Params.bind(p, Enum.map(d.b, &(&1 * 1.0)), "Array(Float64)")
    {cv, p} = Params.bind(p, d.c * 1.0, "Float64")

    unit_sql = """
    SELECT e.u AS u, e.variant AS variant,
      arraySum(arrayMap((x, ak, bk) -> ak * x * x - 2 * bk * x, v.vec, #{av}, #{bv})) + #{cv} AS y, 0.0 AS x
    FROM exposed AS e
    INNER JOIN (
      SELECT user_id AS u, arrayMap(z -> toFloat64(z), vec) AS vec
      FROM #{q.database}.user_behavior_vectors FINAL
      WHERE env_id = {env:UUID} AND space_id = #{sp} AND model_version = #{mv}
        AND length(vec) = #{length(a)}
    ) AS v ON v.u = e.u
    """

    run_stats(ctx, %{"kind" => "builtin"}, exposed, unit_sql, "y", p)
  end

  # no targets yet (no fitted model): no units
  defp policy_distance(_ctx, %{policy: %{}}), do: {:ok, []}

  defp policy_distance(_ctx, _w),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "$policy_distance is only computed in a behavior policy's experiment"
       )}

  # ---- per unit ----

  # `SELECT e.u, e.variant, y, x FROM exposed e LEFT JOIN events ...` for a definition
  defp per_unit(q, p, w, d, cuped?) do
    parts = parts(d)

    with {:ok, conds, p} <- conditions(q, p, parts) do
      {s, p} = Params.bind(p, ms(w.start), "Int64")
      {e, p} = Params.bind(p, ms(w.end), "Int64")

      {events, p} =
        Params.bind(p, parts |> Enum.map(& &1["event"]) |> Enum.uniq(), "Array(String)")

      {cd, p} = Params.bind(p, w.cuped_days, "Int64")
      window = w.window_hours

      {wh, p} =
        if window, do: Params.bind(p, window, "Int64"), else: {nil, p}

      end_sql = "fromUnixTimestamp64Milli(#{e})"
      upper = if wh, do: "e.first_ts + toIntervalHour(#{wh})", else: end_sql
      events_end = if wh, do: "#{end_sql} + toIntervalHour(#{wh})", else: end_sql
      in_y = "ev.ts >= e.first_ts AND ev.ts < #{upper}"
      in_x = "ev.ts < e.first_ts AND ev.ts >= e.first_ts - toIntervalDay(#{cd})"

      cols =
        conds
        |> Enum.with_index()
        |> Enum.map_join(", ", fn {{c, v}, i} -> "toUInt8(#{c}) AS c#{i}, #{v} AS v#{i}" end)

      {y, x} = unit_exprs(d, in_y, in_x, cuped?, end_sql)

      sql = """
      SELECT e.u AS u, e.variant AS variant, #{y} AS y, #{x} AS x
      FROM exposed AS e
      LEFT JOIN (
        SELECT #{q.canon_fn}(user_id) AS u, ts, #{cols}
        FROM #{q.database}.events
        WHERE env_id = {env:UUID} AND is_bot = 0 AND has(#{events}, event)
          AND ts >= fromUnixTimestamp64Milli(#{s}) - toIntervalDay(#{cd}) AND ts < #{events_end}
          AND (#{Enum.map_join(conds, " OR ", &"(#{elem(&1, 0)})")})
      ) AS ev ON ev.u = e.u
      GROUP BY e.u, e.variant
      """

      {:ok, sql, p}
    end
  end

  # the event parts of a definition: one, two (ratio) or the funnel steps
  defp parts(%{"kind" => "ratio"} = d), do: [d["numerator"], d["denominator"]]
  defp parts(%{"kind" => "funnel"} = d), do: d["steps"]
  defp parts(%{"kind" => "mean", "agg" => "avg"} = d), do: [Map.put(d, "agg", "sum")]
  defp parts(d), do: [d]

  # per part: `{condition, value}` SQL over `events` columns
  defp conditions(q, p, parts) do
    Enum.reduce_while(parts, {:ok, [], p}, fn part, {:ok, acc, p} ->
      case condition(q, p, part) do
        {:ok, c, p} -> {:cont, {:ok, acc ++ [c], p}}
        error -> {:halt, error}
      end
    end)
  end

  defp condition(q, p, part) do
    {ev, p} = Params.bind(p, part["event"], "String")
    filters = Definition.filter_structs(part["filters"])

    with :ok <- groups_known(q, filters),
         {:ok, value} <- value(part) do
      {preds, p} =
        Enum.map_reduce(filters, p, fn f, p -> Filter.sql(f, q, p) end)

      {:ok, {Enum.join(["event = #{ev}" | preds], " AND "), value}, p}
    end
  end

  defp groups_known(q, filters) do
    case Enum.find(
           filters,
           &(&1.scope == "group" and not is_map_key(q.group_types, &1.group_type))
         ) do
      nil ->
        :ok

      f ->
        {:error,
         Error.new(
           :invalid_input,
           "unknown group type #{inspect(f.group_type)} in a metric filter"
         )}
    end
  end

  defp value(%{"agg" => agg, "property" => prop})
       when agg in ["sum", "avg"] and is_binary(prop) do
    with {:ok, ref} <- Prop.resolve("event", prop) do
      {_s, _present, num} = Prop.exprs(ref)
      {:ok, "ifNull(#{num}, 0)"}
    end
  end

  defp value(_part), do: {:ok, "1"}

  # `{y, x}` per-unit aggregates
  defp unit_exprs(%{"kind" => "conversion"}, in_y, in_x, cuped?, _end),
    do:
      {"toFloat64(countIf(c0 AND #{in_y}) > 0)",
       if(cuped?, do: "toFloat64(countIf(c0 AND #{in_x}) > 0)", else: "0.0")}

  defp unit_exprs(%{"kind" => "mean", "agg" => "count"}, in_y, in_x, cuped?, _end),
    do:
      {"toFloat64(countIf(c0 AND #{in_y}))",
       if(cuped?, do: "toFloat64(countIf(c0 AND #{in_x}))", else: "0.0")}

  defp unit_exprs(%{"kind" => "mean", "agg" => "avg"}, in_y, _in_x, _cuped?, _end),
    do: {"sumIf(v0, c0 AND #{in_y})", "toFloat64(countIf(c0 AND #{in_y}))"}

  defp unit_exprs(%{"kind" => kind}, in_y, in_x, cuped?, _end) when kind in ["mean", "quantile"],
    do: {"sumIf(v0, c0 AND #{in_y})", if(cuped?, do: "sumIf(v0, c0 AND #{in_x})", else: "0.0")}

  defp unit_exprs(%{"kind" => "ratio"} = d, in_y, _in_x, _cuped?, _end),
    do: {side(d["numerator"], 0, in_y), side(d["denominator"], 1, in_y)}

  defp unit_exprs(%{"kind" => "funnel"} = d, _in_y, _in_x, _cuped?, end_sql) do
    n = length(d["steps"])
    ms = (d["window_hours"] || 24) * 3_600_000
    after_exposure = "ev.ts >= e.first_ts AND ev.ts < #{end_sql}"
    steps = Enum.map_join(0..(n - 1), ", ", &"c#{&1} = 1 AND #{after_exposure}")

    {"toFloat64(windowFunnel(#{ms})(toUInt64(toUnixTimestamp64Milli(ev.ts)), #{steps}) = #{n})",
     "0.0"}
  end

  defp side(%{"agg" => "sum"}, i, in_y), do: "sumIf(v#{i}, c#{i} AND #{in_y})"
  defp side(_count, i, in_y), do: "toFloat64(countIf(c#{i} AND #{in_y}))"

  # ---- statements ----

  defp cap(_ctx, _exposed, _unit_sql, p, %Metric{winsorize_pct: nil}), do: {:ok, nil, p}

  defp cap(ctx, exposed, unit_sql, p, %Metric{winsorize_pct: pct}) do
    sql = """
    WITH exposed AS (#{exposed})
    SELECT quantileExact(#{lit(pct)})(y) FROM (#{unit_sql})
    """

    case query(ctx, sql, p) do
      {:ok, [[cap]]} when is_number(cap) -> {:ok, cap * 1.0, p}
      {:ok, _} -> {:ok, nil, p}
      error -> error
    end
  end

  defp run_stats(ctx, %{"kind" => "quantile"} = d, exposed, unit_sql, yv, p) do
    nu = d["quantile"]

    lo =
      "greatest(0, #{lit(nu)} - #{@z975} * sqrt(#{lit(nu * (1 - nu))} / greatest(length(s), 1)))"

    hi = "least(1, #{lit(nu)} + #{@z975} * sqrt(#{lit(nu * (1 - nu))} / greatest(length(s), 1)))"

    sql = """
    WITH exposed AS (#{exposed})
    SELECT variant, length(s) AS n, #{qexpr(lit(nu))} AS q, #{qexpr(lo)} AS q_lower, #{qexpr(hi)} AS q_upper,
           sum_y, sum_y2
    FROM (
      SELECT variant, arraySort(groupArray(yv)) AS s, sum(yv) AS sum_y, sum(yv * yv) AS sum_y2
      FROM (SELECT variant, #{yv} AS yv FROM (#{unit_sql}))
      GROUP BY variant
    )
    ORDER BY variant
    """

    with {:ok, rows} <- query(ctx, sql, p) do
      {:ok,
       for [v, n, q, lo, hi, sy, sy2] <- rows do
         %{
           variant: v,
           n: n,
           sum_y: sy,
           sum_y2: sy2,
           sum_x: 0.0,
           sum_x2: 0.0,
           sum_xy: 0.0,
           q_n: n,
           q_nstar: n,
           q: q,
           q_lower: lo,
           q_upper: hi
         }
       end}
    end
  end

  defp run_stats(ctx, _d, exposed, unit_sql, yv, p) do
    sql = """
    WITH exposed AS (#{exposed})
    SELECT variant, count() AS n, sum(yv) AS sum_y, sum(yv * yv) AS sum_y2, sum(x) AS sum_x,
           sum(x * x) AS sum_x2, sum(yv * x) AS sum_xy, countIf(x > 0) AS x_pos
    FROM (SELECT variant, #{yv} AS yv, x FROM (#{unit_sql}))
    GROUP BY variant
    ORDER BY variant
    """

    with {:ok, rows} <- query(ctx, sql, p) do
      {:ok,
       for [v, n, sy, sy2, sx, sx2, sxy, xp] <- rows do
         %{
           variant: v,
           n: n,
           sum_y: sy,
           sum_y2: sy2,
           sum_x: sx,
           sum_x2: sx2,
           sum_xy: sxy,
           x_pos: xp
         }
       end}
    end
  end

  # the linearly interpolated quantile (numpy's default) of the sorted array `s` at `level` (SQL)
  defp qexpr(level) do
    h = "((length(s) - 1) * (#{level}))"
    at = fn i -> "arrayElement(s, toUInt64(#{i}))" end
    lo = "floor(#{h}) + 1"
    hi = "least(toUInt64(floor(#{h})) + 2, length(s))"
    "if(length(s) = 0, 0, #{at.(lo)} + (#{h} - floor(#{h})) * (#{at.(hi)} - #{at.(lo)}))"
  end

  defp lit(x) when is_float(x), do: :erlang.float_to_binary(x, [:short])
  defp lit(x) when is_integer(x), do: Integer.to_string(x) <> ".0"

  defp ms(%DateTime{} = t), do: DateTime.to_unix(t, :millisecond)

  defp query(ctx, sql, %Params{map: params}) do
    case Ket.Analytics.query({sql, params},
           conn: ctx.conn,
           settings: @settings,
           timeout: @timeout
         ) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end
end
