defmodule Ket.Experiments.Stats.GB do
  @moduledoc """
  The per-metric analysis with GrowthBook `gbstats` 0.8.0 semantics (MIT; golden fixtures in
  `test/fixtures/experiments`, matched within 1e-6): one baseline against each other variant.

  Statistics (`statistic/2`) from a variant's sufficient statistics (`n, sum_y, sum_y2, sum_x, sum_x2, sum_xy`,
  quantiles also `q_n, q_nstar, q, q_lower, q_upper`), by metric `type`:

    * `"binomial"` proportion (`variance = p(1 − p)`), `"mean"` sample mean (`(Σy² − (Σy)²/n)/(n − 1)`);
    * `cuped: true` on either: regression adjustment with the pre-period covariate in `x`; θ = joint
      cov(y, x) / var(x) of the two compared arms (0 when either joint variance is 0, then it is a plain mean),
      adjusted mean `ȳ − θ x̄`, variance `s_y² + θ² s_x² − 2θ cov`;
    * `"ratio"` (`numerator`/`denominator` each `"count"` or `"binomial"`): `R = Σy/Σx`, delta-method variance;
    * `"quantile_unit"` / `"quantile_event"` (`quantile` = ν): the quantile and its rank-based interval, the
      clustered variance for event quantiles (units = clusters).

  Tests (`compare/4`): `engine` `"frequentist"` Welch t-test (two-sided, or `side: "greater" | "lesser"`), with
  `sequential: true` the asymptotic confidence sequence and its e-value p (Waudby-Smith et al. 2023, eq. 9 and
  155; tuning `n_star`); `"bayesian"` Gaussian posterior of the effect with an optional proper prior
  (`prior: %{proper, mean, stddev}`, on the relative scale), chance to win and risk. `difference_type`
  `"relative"` (default), `"absolute"` or `"scaled"` (absolute × n_b / traffic share / phase days).

  As built: the one-sided "lesser" interval is `[-inf, effect + width]` (gbstats 0.8.0 prints `effect − width`).
  """
  alias Ket.Experiments.Stats.Dist

  @baseline_zero "ZERO_NEGATIVE_BASELINE_VARIATION"
  @zero_variance "ZERO_NEGATIVE_VARIANCE"
  @no_units "NO_UNITS_IN_VARIATION"
  @zero_scaled "ZERO_SCALED_VARIATION_WEIGHT"
  @z975 1.959963984540054

  # ---- statistics ----

  @doc "The test statistic of one variant for a metric (`type`, `cuped`, `numerator`, `denominator`, `quantile`)."
  @spec statistic(map, map) :: map
  def statistic(%{type: "ratio"} = m, v),
    do: %{
      kind: :ratio,
      n: v.n,
      m: base(m[:numerator] || "count", v.n, v.sum_y, v.sum_y2),
      d: base(m[:denominator] || "count", v.n, v.sum_x, v.sum_x2),
      prod: v.sum_xy
    }

  def statistic(%{type: "quantile_unit"} = m, v), do: quantile(:quantile, m, v)

  def statistic(%{type: "quantile_event"} = m, v),
    do:
      :quantile_event
      |> quantile(m, v)
      |> Map.merge(%{
        main_sum: v.sum_y,
        main_sum_sq: v.sum_y2,
        den_sum: v.sum_x,
        den_sum_sq: v.sum_x2,
        prod: v.sum_xy,
        clusters: v.n
      })

  def statistic(%{type: type} = m, v) when type in ["binomial", "mean"] do
    main = if type == "binomial", do: "binomial", else: "count"
    post = base(main, v.n, v.sum_y, v.sum_y2)

    if m[:cuped] == true,
      do: %{
        kind: :ra,
        n: v.n,
        post: post,
        pre: base(main, v.n, v.sum_x, v.sum_x2),
        prod: v.sum_xy,
        theta: 0.0
      },
      else: post
  end

  defp quantile(kind, m, v),
    do: %{
      kind: kind,
      n: v.q_n,
      n_star: v.q_nstar,
      nu: m.quantile,
      q: v.q,
      lower: v.q_lower,
      upper: v.q_upper
    }

  defp base("binomial", n, sum, _sq), do: %{kind: :prop, n: n, sum: sum * 1.0}
  defp base(_count, n, sum, sq), do: %{kind: :mean, n: n, sum: sum * 1.0, sq: sq * 1.0}

  @doc "The (adjusted) mean of a statistic."
  @spec mean(map) :: float
  def mean(%{kind: k, n: 0}) when k in [:prop, :mean], do: 0.0
  def mean(%{kind: k, n: n, sum: s}) when k in [:prop, :mean], do: s / n
  def mean(%{kind: :ratio, m: m, d: d}), do: if(d.sum == 0, do: 0.0, else: m.sum / d.sum)
  def mean(%{kind: :ra, post: p, pre: x, theta: t}), do: mean(p) - t * mean(x)
  def mean(%{q: q}), do: q * 1.0

  @doc "The mean without regression adjustment."
  @spec unadjusted_mean(map) :: float
  def unadjusted_mean(%{kind: :ra, post: p}), do: mean(p)
  def unadjusted_mean(s), do: mean(s)

  @doc "The statistic's variance (per unit; the test divides by n)."
  @spec variance(map) :: float
  def variance(%{kind: :prop} = s), do: mean(s) * (1 - mean(s))
  def variance(%{kind: :mean, n: n}) when n <= 1, do: 0.0
  def variance(%{kind: :mean, n: n, sum: s, sq: sq}), do: (sq - s * s / n) / (n - 1)

  def variance(%{kind: :ratio, n: n} = r) do
    dm = mean(r.d)

    if dm == 0 or n <= 1 do
      0.0
    else
      mm = mean(r.m)
      variance(r.m) / dm ** 2 - 2 * cov(r) * mm / dm ** 3 + mm ** 2 * variance(r.d) / dm ** 4
    end
  end

  def variance(%{kind: :ra, n: n}) when n <= 1, do: 0.0

  def variance(%{kind: :ra, theta: t} = s),
    do: variance(s.post) + t * t * variance(s.pre) - 2 * t * cov(s)

  def variance(%{kind: k, n: n} = s) when k in [:quantile, :quantile_event] do
    v = variance_init(s)
    if n < 100, do: v, else: max(v, 1.0e-5)
  end

  defp variance_init(%{n: n}) when n <= 1, do: 0.0

  defp variance_init(%{kind: :quantile, n: n} = s) do
    w = (s.upper - s.lower) / (2 * @z975)
    s.n_star / n * (n - 1) * w * w
  end

  defp variance_init(%{kind: :quantile_event} = s) do
    if s.nu == 0 or s.clusters <= 1 or s.den_sum <= 0 do
      0.0
    else
      v_iid = variance_init(%{s | kind: :quantile})
      v_nu_iid = s.nu * (1 - s.nu) / s.n
      v_iid * cluster_variance(s) / v_nu_iid
    end
  end

  defp cluster_variance(s) do
    k = s.clusters
    mu_s = s.main_sum / k
    mu_n = s.den_sum / k
    s2s = (s.main_sum_sq / k - mu_s * mu_s) * k / (k - 1)
    s2n = (s.den_sum_sq / k - mu_n * mu_n) * k / (k - 1)
    ssn = (s.prod / k - mu_s * mu_n) * k / (k - 1)
    (s2s - 2 * mu_s * ssn / mu_n + mu_s * mu_s * s2n / (mu_n * mu_n)) / (k * mu_n * mu_n)
  end

  # covariance of the two components of a ratio (m, d) or a regression adjustment (post, pre)
  defp cov(%{n: n}) when n <= 1, do: 0.0
  defp cov(%{kind: :ratio, n: n, m: m, d: d, prod: p}), do: (p - m.sum * d.sum / n) / (n - 1)
  defp cov(%{kind: :ra, n: n, post: y, pre: x, prod: p}), do: (p - y.sum * x.sum / n) / (n - 1)

  @doc "√variance, 0 when the variance is not positive."
  @spec stddev(map) :: float
  def stddev(s) do
    v = variance(s)
    if v <= 0, do: 0.0, else: :math.sqrt(v)
  end

  @doc "Whether the statistic cannot be tested (no positive variance, or too few units for its quantile)."
  @spec zero_variance?(map) :: boolean
  def zero_variance?(%{kind: k, n: n, nu: nu} = s) when k in [:quantile, :quantile_event] do
    m2 = @z975 * @z975

    cond do
      nu <= 0 or nu >= 1 -> true
      n <= m2 * nu / (1 - nu) or n <= m2 * (1 - nu) / nu -> true
      true -> variance_init(s) <= 0 and n < 1000
    end
  end

  def zero_variance?(s), do: variance(s) <= 0

  # ---- CUPED ----

  @doc """
  θ for the regression adjustment of two arms (gbstats `compute_theta`), and both statistics with it set; when θ is
  0 both fall back to their post-period statistic.
  """
  @spec adjust(map, map) :: {map, map, float}
  def adjust(%{kind: :ra} = a, %{kind: :ra} = b) do
    n = a.n + b.n
    post = joint(a.post, b.post, n)
    pre = joint(a.pre, b.pre, n)

    theta =
      if variance(pre) == 0 or variance(post) == 0 do
        0.0
      else
        j = %{kind: :ra, n: n, post: post, pre: pre, prod: a.prod + b.prod, theta: 0.0}
        cov(j) / variance(pre)
      end

    if theta == 0,
      do: {a.post, b.post, 0.0},
      else: {%{a | theta: theta}, %{b | theta: theta}, theta}
  end

  def adjust(a, b), do: {a, b, nil}

  defp joint(%{kind: :prop} = a, b, n), do: %{kind: :prop, n: n, sum: a.sum + b.sum}
  defp joint(a, b, n), do: %{kind: :mean, n: n, sum: a.sum + b.sum, sq: a.sq + b.sq}

  # ---- tests ----

  @doc """
  Compares baseline `a` with `b` (statistics from `statistic/2`, CUPED already applied by `adjust/2`). `cfg`:
  `engine`, `sequential`, `n_star`, `alpha`, `difference_type`, `side` (`"two"` | `"greater"` | `"lesser"`),
  `traffic` (b's configured share, for `"scaled"`), `phase_days`, `inverse`, `prior`. Returns `expected`, `ci`,
  `uplift` (`mean`, `stddev`), `error` and either `p` or `chance_to_win` + `risk` (`[control, treatment]`).
  """
  @spec compare(map, map, map) :: map
  def compare(a, b, %{engine: "bayesian"} = cfg), do: bayesian(a, b, cfg)
  def compare(a, b, cfg), do: frequentist(a, b, cfg)

  defp relative?(cfg), do: Map.get(cfg, :difference_type, "relative") == "relative"

  # gbstats frequentist_diff / frequentist_variance
  defp diff(a, b, cfg) do
    if relative?(cfg),
      do: (mean(b) - mean(a)) / unadjusted_mean(a),
      else: mean(b) - mean(a)
  end

  defp diff_variance(a, b, cfg) do
    {va, vb, ma, mb} = {variance(a), variance(b), unadjusted_mean(a), unadjusted_mean(b)}

    if relative?(cfg),
      do: vb / (ma * ma * b.n) + va * mb * mb / (ma ** 4 * a.n),
      else: vb / b.n + va / a.n
  end

  defp frequentist(a, b, cfg) do
    cond do
      mean(a) == 0 or unadjusted_mean(a) == 0 -> freq_default(@baseline_zero)
      zero_variance?(a) or zero_variance?(b) -> freq_default(@zero_variance)
      true -> a |> freq_result(b, cfg) |> scale(b, cfg, &freq_default/1)
    end
  end

  defp freq_result(a, b, cfg) do
    pe = diff(a, b, cfg)
    var = diff_variance(a, b, cfg)
    se = :math.sqrt(var)
    alpha = Map.get(cfg, :alpha, 0.05)

    {ci, p} =
      if cfg[:sequential] == true,
        do: sequential(a, b, pe, var, alpha, Map.get(cfg, :n_star, 5000)),
        else: t_test(pe, se, dof(a, b), alpha, Map.get(cfg, :side, "two"))

    %{expected: pe, ci: ci, p: p, uplift: %{mean: pe, stddev: se}, error: nil}
  end

  defp t_test(pe, se, dof, alpha, "two") do
    w = Dist.t_ppf(1 - alpha / 2, dof) * se
    {[pe - w, pe + w], 2 * Dist.t_sf(abs(pe / se), dof)}
  end

  defp t_test(pe, se, dof, alpha, "greater"),
    do: {[pe - Dist.t_ppf(1 - alpha, dof) * se, :inf], Dist.t_sf(pe / se, dof)}

  defp t_test(pe, se, dof, alpha, "lesser"),
    do: {[:neg_inf, pe + Dist.t_ppf(1 - alpha, dof) * se], Dist.t_cdf(pe / se, dof)}

  # Welch–Satterthwaite
  defp dof(a, b) do
    {va, vb} = {variance(a), variance(b)}

    (vb / b.n + va / a.n) ** 2 /
      (vb * vb / (b.n * b.n * (b.n - 1)) + va * va / (a.n * a.n * (a.n - 1)))
  end

  @doc """
  The confidence sequence half-width and the sequential p for an effect `pe` with variance `var` (of the effect)
  over `n` total units: `{half_width, p}`.
  """
  @spec sequential_bound(float, float, number, float, number) :: {float, float}
  def sequential_bound(pe, var, n, alpha, n_star) do
    la = -2 * :math.log(alpha)
    rho2 = (la + :math.log(la + 1)) / n_star
    nr = n * rho2 + 1

    w =
      :math.sqrt(var * n) *
        :math.sqrt(2 * nr * :math.log(:math.sqrt(nr) / alpha) / (n * n * rho2))

    st2 = pe * pe * n / var
    # p = min(1, 1 / e-value), in logs: the e-value overflows for large effects
    log_e = rho2 * st2 / (2 * nr) - 0.5 * :math.log(nr)
    {w, if(log_e <= 0, do: 1.0, else: :math.exp(-log_e))}
  end

  defp sequential(a, b, pe, var, alpha, n_star) do
    {w, p} = sequential_bound(pe, var, a.n + b.n, alpha, n_star)
    {[pe - w, pe + w], p}
  end

  defp freq_default(error),
    do: %{expected: 0.0, ci: [0.0, 0.0], p: 1.0, uplift: %{mean: 0.0, stddev: 0.0}, error: error}

  defp bayes_default(error, cfg),
    do: %{
      expected: 0.0,
      ci: [0.0, 0.0],
      chance_to_win: 0.5,
      risk: [0.0, 0.0],
      risk_type: if(relative?(cfg), do: "relative", else: "absolute"),
      uplift: %{mean: 0.0, stddev: 0.0},
      error: error
    }

  # "scaled": the absolute effect per day of the whole population
  defp scale(res, b, %{difference_type: "scaled"} = cfg, default) do
    p = Map.get(cfg, :traffic, 1)

    if p == 0 do
      default.(@zero_scaled)
    else
      k = b.n / p / Map.get(cfg, :phase_days, 1)

      %{
        res
        | expected: res.expected * k,
          ci: Enum.map(res.ci, &mul(&1, k)),
          uplift: %{mean: res.uplift.mean * k, stddev: res.uplift.stddev * k}
      }
    end
  end

  defp scale(res, _b, _cfg, _default), do: res

  defp mul(:inf, _k), do: :inf
  defp mul(:neg_inf, _k), do: :neg_inf
  defp mul(x, k), do: x * k

  defp bayesian(a, b, cfg) do
    relative = relative?(cfg)
    default = &bayes_default(&1, cfg)

    cond do
      relative and (mean(a) == 0 or unadjusted_mean(a) == 0) -> default.(@baseline_zero)
      a.n == 0 or b.n == 0 -> default.(@no_units)
      zero_variance?(a) or zero_variance?(b) -> default.(@zero_variance)
      true -> a |> posterior(b, cfg) |> scale(b, cfg, default)
    end
  end

  defp posterior(a, b, cfg) do
    {pm, pv, proper} = prior(a, cfg)
    dv = diff_variance(a, b, cfg)
    dm = diff(a, b, cfg)
    prec = 1 / dv + if(proper, do: 1 / pv, else: 0)
    mu = if proper, do: (dm / dv + pm / pv) / prec, else: dm
    sd = :math.sqrt(1 / prec)
    alpha = Map.get(cfg, :alpha, 0.05)
    inverse = cfg[:inverse] == true
    p_win = Dist.norm_cdf(mu / sd)
    [rc, rt] = risk(mu, sd)

    %{
      expected: mu,
      ci: [mu + sd * Dist.norm_ppf(alpha / 2), mu + sd * Dist.norm_ppf(1 - alpha / 2)],
      chance_to_win: if(inverse, do: 1 - p_win, else: p_win),
      risk: if(inverse, do: [rt, rc], else: [rc, rt]),
      risk_type: if(relative?(cfg), do: "relative", else: "absolute"),
      uplift: %{mean: mu, stddev: sd},
      error: nil
    }
  end

  # the prior is on the relative scale; absolute analyses rescale it by the baseline mean
  defp prior(a, cfg) do
    p = cfg[:prior] || %{}
    proper = p[:proper] == true
    {m, v} = {Map.get(p, :mean, 0) * 1.0, (Map.get(p, :stddev, 0.1) * 1.0) ** 2}
    base = unadjusted_mean(a)

    if relative?(cfg),
      do: {m, v, proper},
      else: {m * abs(base), v * base * base, proper}
  end

  # [E[max(0, L)], E[max(0, −L)]] for L ~ N(mu, sd²): the loss of keeping control, of shipping treatment
  defp risk(mu, sd) do
    z = mu / sd
    pdf = sd * Dist.norm_pdf(z)
    [mu * Dist.norm_cdf(z) + pdf, pdf - mu * Dist.norm_cdf(-z)]
  end

  # ---- one metric across variants ----

  @doc """
  gbstats `analyze_metric_df` for one metric: `variants` (baseline first, each with its sufficient statistics),
  `metric` (`statistic/2` options plus `inverse`, `prior`) and `analysis` (`engine`, `sequential`, `n_star`,
  `alpha`, `difference_type`, `weights`, `phase_days`). Returns `%{srm: p, variants: [...]}`: every variant's
  `mean` (unadjusted), `stddev`, `users`, and each non-baseline one the test result of `compare/3` (with the
  gbstats `expected` fallbacks), `theta` (CUPED) and its adjusted mean.
  """
  @spec analyze([map], map, map) :: %{srm: float, variants: [map]}
  def analyze([base | rest] = variants, metric, analysis) do
    weights = analysis[:weights] || List.duplicate(1.0, length(variants))
    stat_a = statistic(metric, base)

    {outs, last_a} =
      rest
      |> Enum.with_index(1)
      |> Enum.map_reduce(stat_a, fn {v, i}, _ ->
        {a, b, theta} = adjust(stat_a, statistic(metric, v))
        cfg = test_cfg(metric, analysis, Enum.at(weights, i))
        res = compare(a, b, cfg)
        {variant_out(v, a, b, theta, res), a}
      end)

    baseline = %{
      variant: base.variant,
      users: base.n,
      mean: unadjusted_mean(last_a),
      stddev: stddev(last_a)
    }

    %{srm: srm(Enum.map(variants, & &1.n), weights), variants: [baseline | outs]}
  end

  @doc false
  def test_cfg(metric, analysis, traffic),
    do:
      analysis
      |> Map.take([:engine, :sequential, :n_star, :alpha, :difference_type, :phase_days, :side])
      |> Map.merge(%{traffic: traffic, inverse: metric[:inverse] == true, prior: metric[:prior]})

  defp variant_out(v, a, b, theta, res) do
    expected =
      cond do
        unadjusted_mean(a) <= 0 -> 0.0
        res.expected == 0 -> (mean(b) - mean(a)) / unadjusted_mean(a)
        true -> res.expected
      end

    res
    |> Map.merge(%{
      variant: v.variant,
      users: v.n,
      mean: unadjusted_mean(b),
      stddev: stddev(b),
      expected: expected,
      theta: theta,
      mean_adjusted: if(theta && theta != 0, do: mean(b)),
      baseline_adjusted: if(theta && theta != 0, do: mean(a))
    })
  end

  # ---- SRM ----

  @doc "Sample ratio mismatch p-value: χ² of observed units vs configured weights (zero weights skipped), df = k − 1."
  @spec srm([number], [number]) :: float
  def srm(users, weights) do
    total = Enum.sum(users)
    tw = Enum.sum(weights)

    if total == 0 or length(users) < 2 do
      1.0
    else
      x =
        users
        |> Enum.zip(weights)
        |> Enum.reduce(0.0, fn
          {_o, w}, acc when w <= 0 -> acc
          {o, w}, acc -> acc + (o - w / tw * total) ** 2 / (w / tw * total)
        end)

      Dist.chi2_sf(x, length(users) - 1)
    end
  end
end
