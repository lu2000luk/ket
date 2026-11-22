defmodule Ket.Experiments.Stats do
  @moduledoc """
  The experiment stats engine (05 §8.4, OD-48; pure Elixir, no I/O). `analyze/2` turns per-variant sufficient
  statistics (computed in ClickHouse, §8.3) into the `experiment_results.result` shape; the per-metric math is
  `Ket.Experiments.Stats.GB` (GrowthBook gbstats semantics, golden-tested), the distributions
  `Ket.Experiments.Stats.Dist`. Rollout guards (OD-54) reuse `harm/4`.

  Input of `analyze/2`:

    * `variants`: `[%{variant, n}]` exposed units per variant (SRM), `weights` (`%{variant => share}` or a list in
      `variants` order), `control` (the baseline variant key), `multi_exposed` (units excluded for seeing more than
      one variant);
    * `metrics`: `[%{metric, role ("primary" | "secondary" | "guardrail"), type ("binomial" | "mean" | "ratio" |
      "quantile_unit" | "quantile_event"), direction ("increase" | "decrease"), cuped?, numerator?, denominator?,
      quantile?, variants: [%{variant, n, sum_y, sum_y2, sum_x, sum_x2, sum_xy, x_pos?, q_*?}]}]`.

  `analysis` (defaults): `engine` "frequentist" | "bayesian", `alpha` 0.05, `sequential` true, `n_star` 5000,
  `cuped` true, `prior_sd` 0.3 (nil = flat prior), `prior_mean` 0, `correction` "holm" | "bh" | "none" (primary
  metric across arms; secondary metrics always get Benjamini–Hochberg across metrics × arms and are marked
  exploratory), `difference_type` "relative", `guardrail_alpha` 0.05, `srm_alpha` 0.001, `phase_days` 1.

  Per treatment variant (frequentist): `effect` (and `lift` when relative), fixed-horizon `ci` and `p`, with
  sequential on the confidence sequence `cs` and its always-valid `p_sequential`, `p_adjusted`, `significant`
  (adjusted p of the sequential test when on, else of the fixed one, below α), `outcome` ("win" | "loss" |
  "inconclusive", by `direction`); Bayesian: `chance_to_win`, `risk` (expected loss of shipping it), `risk_control`,
  credible `ci`. CUPED: skipped when the pre-period has fewer than 100 units with x > 0 (`x_pos`, when given) or
  no variance; `mean_cuped` is the adjusted mean. Guardrails also get `harm` (`harm/4`).
  """
  alias Ket.Experiments.Stats.{Dist, GB}

  @defaults %{
    engine: "frequentist",
    alpha: 0.05,
    sequential: true,
    n_star: 5000,
    cuped: true,
    prior_sd: 0.3,
    prior_mean: 0.0,
    correction: "holm",
    difference_type: "relative",
    guardrail_alpha: 0.05,
    srm_alpha: 0.001,
    phase_days: 1
  }
  @cuped_min_units 100
  @analysis_keys Map.keys(@defaults)

  @doc "The analysis settings with defaults filled (atom keys; unknown keys dropped)."
  @spec settings(map | nil) :: map
  def settings(nil), do: @defaults

  def settings(analysis) do
    given =
      analysis
      |> Enum.map(fn {k, v} -> {key(k), v} end)
      |> Enum.filter(fn {k, v} -> k in @analysis_keys and (v != nil or k == :prior_sd) end)
      |> Map.new()

    Map.merge(@defaults, given)
  end

  defp key(k) when is_atom(k), do: k

  defp key(k) when is_binary(k) do
    String.to_existing_atom(k)
  rescue
    ArgumentError -> nil
  end

  @doc "Analyzes one experiment (see the moduledoc for input and output)."
  @spec analyze(map, map | nil) :: map
  def analyze(input, analysis \\ nil) do
    cfg = settings(analysis)
    control = input.control
    order = order(Enum.map(input.variants, & &1.variant), control)
    weights = weights(input[:weights], order)
    units = Enum.map(order, fn v -> Enum.find(input.variants, &(&1.variant == v))[:n] || 0 end)
    srm_p = GB.srm(units, weights)

    metrics =
      input.metrics
      |> Enum.map(&metric(&1, order, weights, cfg))
      |> correct(cfg)

    breached =
      for m <- metrics,
          m.role == "guardrail",
          v <- m.variants,
          v[:harm][:breached] == true,
          do: %{metric: m.metric, key: m.key, variant: v.variant}

    untested = untested(metrics)
    srm = %{p: srm_p, ok: srm_p >= cfg.srm_alpha, units: Map.new(Enum.zip(order, units))}

    %{
      engine: cfg.engine,
      sequential: cfg.engine == "frequentist" and cfg.sequential == true,
      alpha: cfg.alpha,
      control: control,
      srm: srm,
      multi_exposed: input[:multi_exposed] || 0,
      trustworthy: srm_p >= cfg.srm_alpha,
      guardrails: %{breached: breached, untested: untested},
      banners: banners(srm, input[:multi_exposed] || 0, metrics, breached, untested),
      metrics: metrics
    }
  end

  # ---- banners ----

  @min_units 100
  @multi_share 0.01

  @doc """
  The notices a results page shows above the numbers (05 §8.4), most severe first: `srm_mismatch` (error: results
  untrustworthy), `guardrail_breached` (error, per metric and variant), `guardrail_untested` (warning: a guardrail
  moving toward harm that the harm test could not compute), `multi_exposed` (warning: more than 1 % of units saw
  several variants), `low_sample` (info: a variant below 100 units), `metric_error` (info: a comparison
  the engine could not compute, e.g. zero variance). Each is `%{level, code, message}` plus `metric`/`key`/`variant`
  where it applies.
  """
  @spec banners(map, non_neg_integer, [map], [map], [map]) :: [map]
  def banners(srm, multi, metrics, breached, untested \\ []) do
    total = srm.units |> Map.values() |> Enum.sum()

    guard =
      for b <- breached,
          do: %{
            level: "error",
            code: "guardrail_breached",
            metric: b.metric,
            key: b.key,
            variant: b.variant,
            message: "Guardrail #{b.key || b.metric} is harmed in variant #{b.variant}."
          }

    untested_b =
      for u <- untested,
          do: %{
            level: "warning",
            code: "guardrail_untested",
            metric: u.metric,
            key: u.key,
            variant: u.variant,
            message:
              "Guardrail #{u.key || u.metric} moves toward harm in variant #{u.variant} but could not be " <>
                "tested (#{u.error}); no harm is ruled out."
          }

    low =
      for {v, n} <- Enum.sort(srm.units),
          n < @min_units,
          do: %{
            level: "info",
            code: "low_sample",
            variant: v,
            message:
              "Variant #{v} has #{n} units; results stay noisy until every variant has #{@min_units}."
          }

    errors =
      for m <- metrics,
          v <- tl(m.variants),
          v[:error] not in [nil, ""],
          do: %{
            level: "info",
            code: "metric_error",
            metric: m.metric,
            key: m.key,
            variant: v.variant,
            message: "#{m.key || m.metric} in #{v.variant}: #{v.error}"
          }

    srm_banner(srm) ++ guard ++ untested_b ++ multi_banner(multi, total) ++ low ++ errors
  end

  defp srm_banner(%{ok: true}), do: []

  defp srm_banner(srm),
    do: [
      %{
        level: "error",
        code: "srm_mismatch",
        message:
          "Sample ratio mismatch (p = #{num(srm.p)}): exposed units do not match the split " <>
            "weights, so the results are untrustworthy until the cause is found."
      }
    ]

  defp multi_banner(multi, total) do
    if multi > 0 and multi / max(total + multi, 1) > @multi_share,
      do: [
        %{
          level: "warning",
          code: "multi_exposed",
          message:
            "#{multi} units (#{pct(multi / (total + multi))}) saw more than one variant and are excluded."
        }
      ],
      else: []
  end

  # guardrail comparisons the harm test could not compute (zero control mean or variance, e.g. a rare error event
  # absent in control) while the treatment mean moved toward harm: a breach cannot be ruled out
  defp untested(metrics) do
    for m <- metrics,
        m.role == "guardrail",
        [c | ts] = m.variants,
        v <- ts,
        v[:harm][:error] not in [nil, ""],
        is_number(c.mean) and is_number(v.mean),
        if(m.direction == "decrease", do: v.mean > c.mean, else: v.mean < c.mean),
        do: %{metric: m.metric, key: m.key, variant: v.variant, error: v.harm.error}
  end

  defp num(x) when is_float(x), do: :erlang.float_to_binary(x, [{:decimals, 4}, :compact])
  defp num(x), do: to_string(x)

  defp pct(x), do: :erlang.float_to_binary(x * 100.0, [{:decimals, 1}]) <> " %"

  defp order(variants, control),
    do: [control | Enum.reject(Enum.uniq(variants), &(&1 == control))]

  defp weights(nil, order), do: List.duplicate(1.0 / length(order), length(order))
  defp weights(w, _order) when is_list(w), do: Enum.map(w, &(&1 * 1.0))

  defp weights(w, order) when is_map(w),
    do: Enum.map(order, &((Map.get(w, &1) || Map.get(w, to_string(&1)) || 0) * 1.0))

  # ---- one metric ----

  @zero %{n: 0, sum_y: 0.0, sum_y2: 0.0, sum_x: 0.0, sum_x2: 0.0, sum_xy: 0.0}

  defp metric(m, order, weights, cfg) do
    rows = Enum.map(order, fn v -> row(m.variants, v) end)
    cuped = cuped?(m, rows, cfg)
    gm = gb_metric(m, cuped, cfg)
    base = gb_analysis(cfg, weights)

    main = GB.analyze(rows, gm, base)

    fixed =
      if cfg.engine == "frequentist" and cfg.sequential == true,
        do: GB.analyze(rows, gm, %{base | sequential: false}),
        else: main

    harm =
      if m[:role] == "guardrail",
        do:
          Enum.map(tl(rows), fn r ->
            harm(gm, hd(rows), r, Map.put(base, :guardrail_alpha, cfg.guardrail_alpha))
          end)

    [control | treatments] = main.variants

    variants =
      treatments
      |> Enum.with_index()
      |> Enum.map(fn {t, i} ->
        treatment(t, Enum.at(fixed.variants, i + 1), harm && Enum.at(harm, i), m, cfg)
      end)

    %{
      metric: m[:metric],
      key: m[:key],
      role: m[:role] || "secondary",
      type: m.type,
      direction: direction(m),
      exploratory: m[:role] == "secondary" or m[:role] == nil,
      cuped: cuped and Enum.any?(treatments, &(&1.theta not in [nil, 0.0])),
      variants: [control_out(control, treatments) | variants]
    }
  end

  defp row(variants, v) do
    case Enum.find(variants, &(&1.variant == v)) do
      nil -> Map.put(@zero, :variant, v)
      r -> Map.merge(@zero, r)
    end
  end

  defp direction(m), do: m[:direction] || "increase"

  defp cuped?(m, rows, cfg) do
    cfg.cuped == true and m[:cuped] != false and m.type in ["binomial", "mean"] and
      if(Enum.all?(rows, &is_number(&1[:x_pos])),
        do: rows |> Enum.map(& &1.x_pos) |> Enum.sum() >= @cuped_min_units,
        else: true
      )
  end

  defp gb_metric(m, cuped, cfg) do
    prior =
      if cfg.prior_sd == nil,
        do: %{proper: false},
        else: %{proper: true, mean: cfg.prior_mean, stddev: cfg.prior_sd}

    %{
      type: m.type,
      cuped: cuped,
      numerator: m[:numerator],
      denominator: m[:denominator],
      quantile: m[:quantile],
      inverse: direction(m) == "decrease",
      prior: prior
    }
  end

  defp gb_analysis(cfg, weights),
    do: %{
      engine: cfg.engine,
      sequential: cfg.sequential == true,
      n_star: cfg.n_star,
      alpha: cfg.alpha,
      difference_type: cfg.difference_type,
      phase_days: cfg.phase_days,
      weights: weights
    }

  defp control_out(c, treatments) do
    adjusted = Enum.find_value(treatments, & &1.baseline_adjusted)

    %{variant: c.variant, n: c.users, mean: c.mean, stddev: c.stddev}
    |> put_some(:mean_cuped, adjusted)
  end

  defp treatment(t, fixed, harm, m, cfg) do
    base =
      %{
        variant: t.variant,
        n: t.users,
        mean: t.mean,
        stddev: t.stddev,
        effect: t.expected,
        uplift: t.uplift,
        error: t.error
      }
      |> put_some(:mean_cuped, t.mean_adjusted)
      |> put_some(:theta, if(t.theta not in [nil, 0.0], do: t.theta))
      |> put_some(:lift, if(cfg.difference_type == "relative", do: t.expected))
      |> put_some(:harm, harm)

    if cfg.engine == "bayesian",
      do: bayes_out(base, t, cfg),
      else: freq_out(base, t, fixed, m, cfg)
  end

  defp freq_out(base, t, fixed, m, cfg) do
    seq? = cfg.sequential == true
    out = Map.merge(base, %{ci: fixed.ci, p: fixed.p})
    out = if seq?, do: Map.merge(out, %{cs: t.ci, p_sequential: t.p}), else: out
    p = if seq?, do: t.p, else: fixed.p
    Map.merge(out, verdict(p, p, t.expected, m, cfg))
  end

  defp bayes_out(base, t, cfg) do
    [rc, rt] = t.risk
    ctw = t.chance_to_win

    outcome =
      cond do
        t.error != nil -> "inconclusive"
        ctw >= 1 - cfg.alpha -> "win"
        ctw <= cfg.alpha -> "loss"
        true -> "inconclusive"
      end

    Map.merge(base, %{
      ci: t.ci,
      chance_to_win: ctw,
      risk: rt,
      risk_control: rc,
      significant: outcome != "inconclusive",
      outcome: outcome
    })
  end

  # `p_test` is the p the correction adjusts (the sequential one when on); `p_adj` the adjusted one
  defp verdict(p_test, p_adj, effect, m, cfg) do
    significant = p_adj < cfg.alpha and effect != 0
    better = if direction(m) == "decrease", do: effect < 0, else: effect > 0

    %{
      p_test: p_test,
      p_adjusted: p_adj,
      significant: significant,
      outcome:
        cond do
          not significant -> "inconclusive"
          better -> "win"
          true -> "loss"
        end
    }
  end

  # ---- guardrails ----

  @doc """
  One-sided test for harm of `treatment` against `control` on a metric (`GB.statistic/2` options, `inverse` for
  decrease metrics) at `analysis.guardrail_alpha` (default 0.05): with `sequential` the confidence sequence at
  2α (one-sided α), else the fixed-horizon one-sided t-test. Returns `%{breached, p | nil, bound, effect}`, where
  `bound` is the end of the interval on the harmful side's opposite (a breach: it is past 0 toward harm).
  """
  @spec harm(map, map, map, map) :: map
  def harm(metric, control, treatment, analysis) do
    a0 = GB.statistic(metric, control)
    {a, b, _} = GB.adjust(a0, GB.statistic(metric, treatment))
    alpha = Map.get(analysis, :guardrail_alpha) || 0.05
    lesser? = metric[:inverse] != true

    cfg =
      analysis
      |> Map.take([:n_star, :difference_type])
      |> Map.merge(%{engine: "frequentist", traffic: 1, inverse: false})

    if Map.get(analysis, :sequential) == true do
      r = GB.compare(a, b, Map.merge(cfg, %{sequential: true, alpha: 2 * alpha}))
      [lo, hi] = r.ci
      bound = if lesser?, do: hi, else: lo
      breached = r.error == nil and if(lesser?, do: hi < 0, else: lo > 0)
      %{breached: breached, p: nil, bound: bound, effect: r.expected, error: r.error}
    else
      side = if lesser?, do: "lesser", else: "greater"
      r = GB.compare(a, b, Map.merge(cfg, %{sequential: false, alpha: alpha, side: side}))
      bound = if lesser?, do: List.last(r.ci), else: hd(r.ci)
      breached = r.error == nil and r.p < alpha
      %{breached: breached, p: r.p, bound: bound, effect: r.expected, error: r.error}
    end
  end

  # ---- multiple testing ----

  defp correct(metrics, %{engine: "bayesian"}), do: Enum.map(metrics, &drop_p_test/1)

  defp correct(metrics, cfg) do
    primary = for {m, i} <- Enum.with_index(metrics), m.role == "primary", do: i
    secondary = for {m, i} <- Enum.with_index(metrics), m.exploratory, do: i

    metrics
    |> adjust_group(primary, cfg.correction, cfg)
    |> adjust_group(secondary, "bh", cfg)
    |> Enum.map(&drop_p_test/1)
  end

  defp adjust_group(metrics, idx, method, cfg) when method in ["holm", "bh"] do
    slots =
      for i <- idx,
          {v, j} <- Enum.with_index(Enum.at(metrics, i).variants),
          j > 0 and is_number(v[:p_test]),
          do: {i, j, v.p_test}

    adjusted = adjust_p(Enum.map(slots, &elem(&1, 2)), method)

    slots
    |> Enum.zip(adjusted)
    |> Enum.reduce(metrics, fn {{i, j, _}, p}, ms ->
      List.update_at(ms, i, fn m ->
        %{m | variants: List.update_at(m.variants, j, &reverdict(&1, p, m, cfg))}
      end)
    end)
  end

  defp adjust_group(metrics, _idx, _method, _cfg), do: metrics

  defp reverdict(v, p, m, cfg), do: Map.merge(v, verdict(v.p_test, p, v.effect, m, cfg))

  defp drop_p_test(m),
    do: %{m | variants: Enum.map(m.variants, &Map.delete(&1, :p_test))}

  defp adjust_p(ps, "holm"), do: holm(ps)
  defp adjust_p(ps, "bh"), do: bh(ps)

  @doc "Holm–Bonferroni adjusted p-values (same order as `ps`)."
  @spec holm([float]) :: [float]
  def holm([]), do: []

  def holm(ps) do
    m = length(ps)

    {adj, _} =
      ps
      |> Enum.with_index()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.with_index()
      |> Enum.map_reduce(0.0, fn {{p, i}, rank}, run ->
        run = max(run, min(1.0, (m - rank) * p))
        {{i, run}, run}
      end)

    adj |> Enum.sort() |> Enum.map(&elem(&1, 1))
  end

  @doc "Benjamini–Hochberg adjusted p-values (same order as `ps`)."
  @spec bh([float]) :: [float]
  def bh([]), do: []

  def bh(ps) do
    m = length(ps)

    {adj, _} =
      ps
      |> Enum.with_index()
      |> Enum.sort_by(&elem(&1, 0), :desc)
      |> Enum.with_index()
      |> Enum.map_reduce(1.0, fn {{p, i}, k}, run ->
        run = min(run, min(1.0, p * m / (m - k)))
        {{i, run}, run}
      end)

    adj |> Enum.sort() |> Enum.map(&elem(&1, 1))
  end

  # ---- power / MDE ----

  @doc """
  Sample size and minimum detectable effect for a two-sample test (05 §8.4): `n_per_arm = 2(z₁₋α′/₂ + z₁₋β)²
  s²/Δ²` with `Δ = mde · mean` and α′ = α / (arms − 1) (Bonferroni across treatment arms). `params`: `mean`, `sd`
  (for a conversion rate p: √(p(1 − p))), `alpha` (0.05), `power` (0.8), `arms` (2), and `mde` (relative) and/or
  `n_per_arm`. Returns `n_per_arm`/`n_total` for an `mde`, `mde_given` (relative) for an `n_per_arm`, and with both
  `power_given`, the power the given sample has at that `mde`.
  """
  @spec power(map) :: {:ok, map} | {:error, String.t()}
  def power(params) do
    alpha = params[:alpha] || 0.05
    power = params[:power] || 0.8
    arms = params[:arms] || 2
    mean = params[:mean]
    sd = params[:sd]

    case Enum.find(power_checks(mean, sd, alpha, power, arms), &(not elem(&1, 0))) do
      nil -> {:ok, power_out(mean, sd, alpha, power, arms, params)}
      {_, msg} -> {:error, msg}
    end
  end

  defp power_checks(mean, sd, alpha, power, arms),
    do: [
      {is_number(mean) and mean != 0, "power needs a non-zero baseline mean"},
      {is_number(sd) and sd > 0, "power needs a positive standard deviation"},
      {prob?(alpha) and prob?(power), "alpha and power in (0, 1)"},
      {is_integer(arms) and arms >= 2, "arms must be at least 2"}
    ]

  defp prob?(x), do: is_number(x) and x > 0 and x < 1

  defp power_out(mean, sd, alpha, power, arms, params) do
    za = Dist.norm_ppf(1 - alpha / (arms - 1) / 2)
    zb = Dist.norm_ppf(power)
    base = %{alpha: alpha, power: power, arms: arms, mean: mean, sd: sd}

    base =
      case params[:mde] do
        mde when is_number(mde) and mde != 0 ->
          delta = mde * mean
          n = 2 * (za + zb) ** 2 * sd * sd / (delta * delta)
          Map.merge(base, %{mde: mde, n_per_arm: n, n_total: n * arms})

        _ ->
          base
      end

    case params[:n_per_arm] do
      n when is_number(n) and n > 0 ->
        se = :math.sqrt(2 * sd * sd / n)
        mde = (za + zb) * se / abs(mean)
        out = %{n_given: n, mde_given: mde}

        out =
          if is_number(base[:mde]) do
            d = base.mde * abs(mean) / se
            Map.put(out, :power_given, Dist.norm_cdf(d - za) + Dist.norm_cdf(-d - za))
          else
            out
          end

        Map.merge(base, out)

      _ ->
        base
    end
  end

  defp put_some(m, _k, nil), do: m
  defp put_some(m, k, v), do: Map.put(m, k, v)
end
