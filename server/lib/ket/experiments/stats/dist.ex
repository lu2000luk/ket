defmodule Ket.Experiments.Stats.Dist do
  @moduledoc """
  The distributions the stats engine needs (05 §8.4 numerics), in plain floats:

    * normal `cdf`/`sf` from `:math.erfc` (double precision), `ppf` by Acklam's rational approximation refined by one
      Halley step (relative error about 1e-15);
    * Student t `t_cdf`/`t_sf` through the regularized incomplete beta function (Lentz continued fraction) and
      `t_ppf` by Newton on the cdf, started at the normal quantile (always on the near side of the root, where the
      cdf is concave, so it converges monotonically);
    * `chi2_sf` through the regularized upper incomplete gamma function (series below `a + 1`, continued fraction
      above);
    * `lgamma` by the Lanczos approximation (g = 7, 9 terms).

  Checked against scipy on the golden fixtures (`test/fixtures/experiments`).
  """

  @sqrt2 :math.sqrt(2.0)
  @sqrt2pi :math.sqrt(2.0 * :math.pi())
  @eps 1.0e-16
  @tiny 1.0e-300

  # ---- normal ----

  @doc "Standard normal cdf Φ(x)."
  @spec norm_cdf(float) :: float
  def norm_cdf(x), do: 0.5 * :math.erfc(-x / @sqrt2)

  @doc "Standard normal survival 1 − Φ(x), exact in the upper tail."
  @spec norm_sf(float) :: float
  def norm_sf(x), do: 0.5 * :math.erfc(x / @sqrt2)

  @doc "Standard normal density φ(x)."
  @spec norm_pdf(float) :: float
  def norm_pdf(x), do: :math.exp(-0.5 * x * x) / @sqrt2pi

  @a [
    -3.969683028665376e+01,
    2.209460984245205e+02,
    -2.759285104469687e+02,
    1.383577518672690e+02,
    -3.066479806614716e+01,
    2.506628277459239e+00
  ]
  @b [
    -5.447609879822406e+01,
    1.615858368580409e+02,
    -1.556989798598866e+02,
    6.680131188771972e+01,
    -1.328068155288572e+01
  ]
  @c [
    -7.784894002430293e-03,
    -3.223964580411365e-01,
    -2.400758277161838e+00,
    -2.549732539343734e+00,
    4.374664141464968e+00,
    2.938163982698783e+00
  ]
  @d [7.784695709041462e-03, 3.224671290700398e-01, 2.445134137142996e+00, 3.754408661907416e+00]

  @doc "Standard normal quantile Φ⁻¹(p); ±infinity at 0 and 1 are returned as `:neg_inf` / `:inf`."
  @spec norm_ppf(float) :: float | :inf | :neg_inf
  def norm_ppf(p) when p <= 0, do: :neg_inf
  def norm_ppf(p) when p >= 1, do: :inf
  def norm_ppf(p) when p > 0.5, do: -lower_ppf(1.0 - p)
  def norm_ppf(p), do: lower_ppf(p)

  # p in (0, 0.5]: Acklam, then one Halley step on the cdf (accurate there since Φ(x) ≈ p, not ≈ 1)
  defp lower_ppf(p) do
    x =
      if p < 0.02425 do
        q = :math.sqrt(-2 * :math.log(p))
        poly(@c, q) / (poly(@d, q) * q + 1)
      else
        q = p - 0.5
        r = q * q
        poly(@a, r) * q / (poly(@b, r) * r + 1)
      end

    e = norm_cdf(x) - p
    u = e * @sqrt2pi * :math.exp(x * x / 2)
    x - u / (1 + x * u / 2)
  end

  defp poly(coefs, x), do: Enum.reduce(coefs, 0.0, fn c, acc -> acc * x + c end)

  # ---- gamma family ----

  @lanczos [
    0.99999999999980993,
    676.5203681218851,
    -1259.1392167224028,
    771.32342877765313,
    -176.61502916214059,
    12.507343278686905,
    -0.13857109526572012,
    9.9843695780195716e-6,
    1.5056327351493116e-7
  ]

  @doc "ln Γ(x) for x > 0."
  @spec lgamma(float) :: float
  def lgamma(x) when x < 0.5,
    do: :math.log(:math.pi() / abs(:math.sin(:math.pi() * x))) - lgamma(1 - x)

  def lgamma(x) do
    x = x - 1
    [c0 | cs] = @lanczos

    a =
      cs
      |> Enum.with_index(1)
      |> Enum.reduce(c0, fn {c, i}, acc -> acc + c / (x + i) end)

    t = x + 7.5
    0.5 * :math.log(2 * :math.pi()) + (x + 0.5) * :math.log(t) - t + :math.log(a)
  end

  @doc "Regularized upper incomplete gamma Q(a, x)."
  @spec gamma_q(float, float) :: float
  def gamma_q(_a, x) when x <= 0, do: 1.0
  def gamma_q(a, x) when x < a + 1, do: 1.0 - gamma_series(a, x)
  def gamma_q(a, x), do: gamma_cf(a, x)

  defp gamma_series(a, x) do
    sum = series(a, x, a, 1 / a, 1 / a, 0)
    sum * :math.exp(-x + a * :math.log(x) - lgamma(a))
  end

  defp series(_a, _x, _ap, _del, sum, 100_000), do: sum

  defp series(a, x, ap, del, sum, i) do
    ap = ap + 1
    del = del * x / ap
    sum = sum + del
    if abs(del) < abs(sum) * @eps, do: sum, else: series(a, x, ap, del, sum, i + 1)
  end

  defp gamma_cf(a, x) do
    b = x + 1 - a
    c = 1 / @tiny
    d = 1 / b
    h = lentz_gamma(a, b, c, d, d, 1)
    :math.exp(-x + a * :math.log(x) - lgamma(a)) * h
  end

  defp lentz_gamma(_a, _b, _c, _d, h, 100_000), do: h

  defp lentz_gamma(a, b, c, d, h, i) do
    an = -i * (i - a)
    b = b + 2
    d = nonzero(an * d + b)
    c = nonzero(b + an / c)
    d = 1 / d
    del = d * c
    h = h * del
    if abs(del - 1) < @eps, do: h, else: lentz_gamma(a, b, c, d, h, i + 1)
  end

  @doc "χ² survival function with `k` degrees of freedom."
  @spec chi2_sf(float, number) :: float
  def chi2_sf(x, k), do: gamma_q(k / 2, x / 2)

  # ---- beta / Student t ----

  @doc "Regularized incomplete beta I_x(a, b)."
  @spec beta_i(float, float, float) :: float
  def beta_i(x, a, b), do: beta_i(x, 1 - x, a, b)

  # `y` = 1 − x, passed separately so callers keep its precision when x is close to 1
  defp beta_i(x, _y, _a, _b) when x <= 0, do: 0.0
  defp beta_i(_x, y, _a, _b) when y <= 0, do: 1.0

  defp beta_i(x, y, a, b) do
    lbt = lgamma(a + b) - lgamma(a) - lgamma(b) + a * :math.log(x) + b * :math.log(y)

    if x < (a + 1) / (a + b + 2),
      do: :math.exp(lbt) * beta_cf(a, b, x) / a,
      else: 1 - :math.exp(lbt) * beta_cf(b, a, y) / b
  end

  defp beta_cf(a, b, x) do
    qab = a + b
    qap = a + 1
    d = 1 / nonzero(1 - qab * x / qap)
    lentz_beta(a, b, x, 1.0, d, d, 1)
  end

  defp lentz_beta(_a, _b, _x, _c, _d, h, 200_000), do: h

  defp lentz_beta(a, b, x, c, d, h, m) do
    m2 = 2 * m
    aa = m * (b - m) * x / ((a - 1 + m2) * (a + m2))
    d = 1 / nonzero(1 + aa * d)
    c = nonzero(1 + aa / c)
    h = h * d * c
    aa = -(a + m) * (a + b + m) * x / ((a + m2) * (a + 1 + m2))
    d = 1 / nonzero(1 + aa * d)
    c = nonzero(1 + aa / c)
    del = d * c
    h = h * del
    if abs(del - 1) < @eps, do: h, else: lentz_beta(a, b, x, c, d, h, m + 1)
  end

  defp nonzero(v) when abs(v) < @tiny, do: @tiny
  defp nonzero(v), do: v

  @doc "Student t cdf with `df` (> 0, may be fractional) degrees of freedom."
  @spec t_cdf(float, float) :: float
  def t_cdf(x, df) when x < 0, do: 0.5 * tail(x, df)
  def t_cdf(x, df), do: 1 - 0.5 * tail(x, df)

  @doc "Student t survival function 1 − cdf, exact in the upper tail."
  @spec t_sf(float, float) :: float
  def t_sf(x, df), do: t_cdf(-x, df)

  # P(|T| > |x|)
  defp tail(x, df), do: beta_i(df / (df + x * x), x * x / (df + x * x), df / 2, 0.5)

  @doc "Student t density."
  @spec t_pdf(float, float) :: float
  def t_pdf(x, df),
    do:
      :math.exp(
        lgamma((df + 1) / 2) - lgamma(df / 2) - 0.5 * :math.log(df * :math.pi()) -
          (df + 1) / 2 * :math.log(1 + x * x / df)
      )

  @doc "Student t quantile."
  @spec t_ppf(float, float) :: float | :inf | :neg_inf
  def t_ppf(p, _df) when p <= 0, do: :neg_inf
  def t_ppf(p, _df) when p >= 1, do: :inf
  def t_ppf(p, df) when p < 0.5, do: -t_ppf(1 - p, df)
  def t_ppf(p, df), do: newton(p, df, max(norm_ppf(p), 0.0), 0)

  defp newton(_p, _df, x, 500), do: x

  defp newton(p, df, x, i) do
    step = (t_sf(x, df) - (1 - p)) / t_pdf(x, df)
    x2 = x + step
    if abs(step) <= 1.0e-14 * max(1.0, abs(x2)), do: x2, else: newton(p, df, x2, i + 1)
  end
end
