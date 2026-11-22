defmodule Ket.Experiments.Guards do
  @moduledoc """
  Guard checks of guarded rollouts (05 §5.2, OD-54: a thin layer on the experiments stats engine, no statistics of
  its own). A rollout plan (`Ket.Flags.Rollouts`) with `guards` compares, since it was set (`started_at`):

    * treatment: units exposed through the plan's rule (in its rollout, `rule_id` = the rule);
    * control: units that matched the rule but fell out of its rollout (`rule_id` = `$fallthrough:<rule>`, which
      `Ket.Flags.Eval` records while the rule is guarded). Inclusion is hash-randomized, so this is a randomized
      comparison. Units seen in both (the rollout grew past them) are left out.

  Per guard (`metric`: `$crash_rate`, `$error_event_rate` with `event`, `$ai_error_rate`, or a metric of the
  library by `met_` id or key) the per-arm sufficient statistics come from `Ket.Experiments.SQL` and
  `Ket.Experiments.Stats.harm/4` runs the one-sided sequential test (confidence sequence, α = 0.05 one-sided) on
  the relative difference:

    * `max_relative_increase` t: breached when the sequence's lower bound of (treatment − control) / control is
      above t (an increase is the harm);
    * `max_relative_decrease` t: breached when its upper bound is below −t;
    * `max_absolute` a: breached when the treatment's rate (or mean) is above a with at least `min_units`
      (default #{100}) treatment units, the practical net for rare events whose control rate is 0.

  A breached guard halts the plan through `Ket.Flags.Rollouts.halt/4`: `rollback` when any breached guard says so,
  else `pause`. Every check stores its evidence on the plan (`guard_results`, also when nothing is breached).

  `check_due/1` (`Ket.Experiments.Jobs.Guards`, every 5 minutes) checks every active guarded plan not checked in
  the last 4 minutes; a plan without guards costs no ClickHouse query. ClickHouse opts as in `Ket.Experiments`.
  """
  require Logger

  alias Ket.{Error, Experiments}
  alias Ket.Experiments.{Definition, Metric, SQL, Stats}
  alias Ket.Flags.{RolloutPlan, Rollouts}

  @min_units 100
  @alpha 0.05
  @n_star 5000
  @every_s 240

  @doc "Checks every guarded plan due at `now`; returns how many were checked."
  @spec check_due(keyword) :: non_neg_integer
  def check_due(opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    now
    |> DateTime.add(-@every_s, :second)
    |> Rollouts.guarded_due()
    |> Enum.count(fn p ->
      case check(p, Keyword.put(opts, :now, now)) do
        {:ok, _} ->
          true

        {:error, e} ->
          Logger.warning("rollout plan #{p.id}: guard check failed (#{e.code})")
          false
      end
    end)
  end

  @doc """
  Runs the guards of plan `p` now (opts `now`, `halt` (default true; false: report only, nothing stored),
  `results` (results computed before, e.g. outside a transaction: no query runs), plus the ClickHouse opts).
  Returns `%{plan, results, halted}` (`halted`: the action taken, or nil).
  """
  @spec check(RolloutPlan.t(), keyword) :: {:ok, map} | {:error, Error.t()}
  def check(%RolloutPlan{} = p, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()

    case opts[:results] do
      results when is_list(results) -> decide(p, results, now, opts[:halt] != false)
      _ -> run(p, now, opts)
    end
  end

  defp run(p, now, opts) do
    with {:ok, ctx} <- Experiments.ctx(p.env_id, opts),
         {:ok, project_id} <- project_id(p.env_id) do
      w = %{
        flag_key: p.key,
        rule: p.rule_id,
        start: p.started_at || p.inserted_at,
        end: now,
        cuped_days: 1,
        window_hours: nil
      }

      results = Enum.map(p.guards || [], &guard(ctx, w, project_id, &1))
      decide(p, results, now, opts[:halt] != false)
    end
  end

  defp decide(p, results, _now, false), do: {:ok, %{plan: p, results: results, halted: nil}}

  defp decide(p, results, now, true) do
    :ok = Rollouts.record_guards(p, results, now)

    case Enum.filter(results, & &1.breached) do
      [] ->
        with {:ok, p} <- reload(p), do: {:ok, %{plan: p, results: results, halted: nil}}

      breached ->
        action = if Enum.any?(breached, &(&1.action == "rollback")), do: "rollback", else: "pause"
        Logger.warning("rollout plan #{p.id}: guard breached, #{action}")

        with {:ok, p} <- Rollouts.halt(p, action, breached, now),
             do: {:ok, %{plan: p, results: results, halted: action}}
    end
  end

  defp reload(p), do: Rollouts.get(p.env_id, %{id: p.id})

  # ---- one guard ----

  defp guard(ctx, w, project_id, g) do
    base = %{metric: g["metric"], action: g["action"], breached: false, checks: []}

    with {:ok, type, rows} <- stats(ctx, w, project_id, g),
         {:ok, control, treatment} <- arms(rows) do
      evaluate(base, g, type, control, treatment)
    else
      {:error, %Error{} = e} -> Map.put(base, :error, e.message)
      {:error, msg} when is_binary(msg) -> Map.put(base, :error, msg)
    end
  end

  defp stats(ctx, w, _project_id, %{"metric" => m}) when m in ["$crash_rate", "$ai_error_rate"] do
    with {:ok, rows} <- SQL.builtin(ctx, w, m),
         do: {:ok, if(m == "$crash_rate", do: "binomial", else: "ratio"), rows}
  end

  defp stats(ctx, w, _project_id, %{"metric" => "$error_event_rate", "event" => event}) do
    d = %{"kind" => "conversion", "event" => event, "filters" => [], "window_hours" => nil}

    with {:ok, rows} <- SQL.metric(ctx, w, %Metric{definition: d}, %{}, false),
         do: {:ok, "binomial", rows}
  end

  defp stats(ctx, w, project_id, %{"metric" => ref}) do
    with {:ok, m} <- Experiments.get_metric(project_id, ref),
         type = Definition.stats_type(m.definition),
         :ok <-
           if(type == "quantile_unit", do: {:error, "quantile metrics cannot guard"}, else: :ok),
         {:ok, rows} <- SQL.metric(ctx, w, m, %{}, false),
         do: {:ok, type, rows}
  end

  @zero %{n: 0, sum_y: 0.0, sum_y2: 0.0, sum_x: 0.0, sum_x2: 0.0, sum_xy: 0.0}

  defp arms(rows) do
    by = Map.new(rows, &{&1.variant, Map.merge(@zero, &1)})

    {:ok, by["control"] || Map.put(@zero, :variant, "control"),
     by["treatment"] || Map.put(@zero, :variant, "treatment")}
  end

  defp evaluate(base, g, type, control, treatment) do
    gm = %{type: type, cuped: false, numerator: "count", denominator: "count"}
    min_units = g["min_units"] || @min_units

    checks =
      [
        relative(g["max_relative_increase"], "relative_increase", gm, control, treatment),
        relative(g["max_relative_decrease"], "relative_decrease", gm, control, treatment),
        absolute(g["max_absolute"], gm, treatment, min_units)
      ]
      |> Enum.reject(&is_nil/1)

    breached = Enum.find(checks, & &1.breached)

    Map.merge(base, %{
      breached: breached != nil,
      reason: breached && breached.test,
      checks: checks,
      control: arm(gm, control),
      treatment: arm(gm, treatment),
      min_units: min_units
    })
  end

  defp relative(nil, _test, _gm, _c, _t), do: nil

  defp relative(threshold, test, gm, control, treatment) do
    # harm = an increase (decrease is good: inverse) or a decrease
    inverse = test == "relative_increase"

    r =
      Stats.harm(Map.put(gm, :inverse, inverse), control, treatment, %{
        sequential: true,
        n_star: @n_star,
        difference_type: "relative",
        guardrail_alpha: @alpha
      })

    breached =
      r.error == nil and is_number(r.bound) and
        if(inverse, do: r.bound > threshold, else: r.bound < -threshold)

    %{
      test: test,
      threshold: threshold,
      lift: r.effect,
      bound: r.bound,
      error: r.error,
      breached: breached
    }
  end

  defp absolute(nil, _gm, _t, _min), do: nil

  defp absolute(cap, gm, treatment, min_units) do
    mean = mean(gm, treatment)

    %{
      test: "absolute",
      threshold: cap,
      value: mean,
      units: treatment.n,
      breached: treatment.n >= min_units and is_number(mean) and mean > cap
    }
  end

  defp arm(gm, row), do: %{n: row.n, mean: mean(gm, row)}

  defp mean(_gm, %{n: 0}), do: nil

  defp mean(gm, row), do: gm |> Stats.GB.statistic(row) |> Stats.GB.unadjusted_mean()

  defp project_id(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env.project_id}
    end
  end
end
