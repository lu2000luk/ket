defmodule Ket.Policies.Deltas do
  @moduledoc """
  Delta estimators of a policy fit (05 §8.6.3; pure Elixir, no I/O), per dimension of the space's vectors, from
  the sufficient statistics `Ket.Policies.SQL` aggregates.

    * `cuped/2` (randomized units): `Ket.Experiments.Stats.GB` regression adjustment per dim, `θ_k =
      cov(y_k, x_k)/var(x_k)` pooled over the two arms, `Δ_k = (ȳ_tk − θ_k x̄_tk) − (ȳ_ck − θ_k x̄_ck)`,
      `se_k = √(s̃²_tk/n_t + s̃²_ck/n_c)` with the adjusted variances (05 §8.4); θ = 0 when either joint variance is 0;
    * `ipw/3` (observational units): the Hájek inverse-propensity-weighted difference-in-differences of `d = y − x`,
      `μ = Σ w d / Σ w` per arm, `Δ = μ_t − μ_c`, `se` = the sandwich (robust M-estimator) standard error
      `√(Σ w²(d − μ)² / (Σ w)²)` per arm combined, times `inflate` (1.5);
    * `tau2/1` and `shrink/2`: empirical-Bayes shrinkage `Δ̃_k = Δ_k · τ_k² / (τ_k² + se_k²)` with the method-of-moments
      prior variance `τ_k² = max(0, mean over the fit's variants of (Δ_k² − se_k²))`;
    * `toward/3`: per-cluster deltas shrunk toward the global one, `w_c Δ_c + (1 − w_c) Δ̃_global`,
      `w_c = n_c / (n_c + 500)`;
    * `heterogeneity/1` **[added, #154]**: Cochran's Q per dim of the per-cluster estimates around their
      inverse-variance mean, summed over dims (treated as independent) with `Σ_k (m_k − 1)` degrees of freedom;
      a small `p` says the clusters really respond differently, so per-cluster deltas are worth their noise;
    * `srm/1`: χ² of explore-arm units per listed variant against equal shares.
  """
  alias Ket.Experiments.Stats.{Dist, GB}

  @cluster_prior 500
  # z(0.975) + z(0.8): the effect a two-sided 5 % test detects with 80 % power is this many standard errors
  @mde_z 2.801585218

  @type sums :: %{
          required(:n) => non_neg_integer(),
          required(:sy) => [float()],
          required(:syy) => [float()],
          required(:sx) => [float()],
          required(:sxx) => [float()],
          required(:sxy) => [float()],
          optional(atom()) => term()
        }
  @type estimate :: %{delta: [float()], se: [float()]}

  @doc "Empty sufficient statistics of `d` dims."
  @spec empty(non_neg_integer()) :: sums()
  def empty(d) do
    z = List.duplicate(0.0, d)
    %{n: 0, sy: z, syy: z, sx: z, sxx: z, sxy: z, ne: 0, dmin: nil, dmax: nil}
  end

  @doc "Adds sufficient statistics (rows of `Ket.Policies.SQL.stats/2`)."
  @spec add(sums(), map()) :: sums()
  def add(a, b),
    do: %{
      n: a.n + b.n,
      sy: plus(a.sy, b.sy),
      syy: plus(a.syy, b.syy),
      sx: plus(a.sx, b.sx),
      sxx: plus(a.sxx, b.sxx),
      sxy: plus(a.sxy, b.sxy),
      ne: Map.get(a, :ne, 0) + Map.get(b, :ne, 0),
      dmin: earliest(a[:dmin], b[:dmin]),
      dmax: latest(a[:dmax], b[:dmax])
    }

  @doc "Sums a list of rows (`empty(d)` for none)."
  @spec sum([map()], non_neg_integer()) :: sums()
  def sum(rows, d), do: Enum.reduce(rows, empty(d), &add(&2, &1))

  defp plus(a, b), do: Enum.zip_with(a, b, &(&1 + &2))

  defp earliest(nil, b), do: b
  defp earliest(a, nil), do: a
  defp earliest(a, b), do: Enum.min([a, b], Date)

  defp latest(nil, b), do: b
  defp latest(a, nil), do: a
  defp latest(a, b), do: Enum.max([a, b], Date)

  @doc "Days spanned by the first exposures of the arms (0 without units)."
  @spec days([sums()]) :: non_neg_integer()
  def days(arms) do
    mins = for a <- arms, a[:dmin], do: a.dmin
    maxs = for a <- arms, a[:dmax], do: a.dmax

    if mins == [] or maxs == [],
      do: 0,
      else: Date.diff(Enum.max(maxs, Date), Enum.min(mins, Date)) + 1
  end

  # ---- randomized ----

  @doc "CUPED per dim of treatment `t` against control `c`; nil when an arm has fewer than 2 units."
  @spec cuped(sums(), sums()) :: %{delta: [float()], se: [float()], theta: [float()]} | nil
  def cuped(%{n: nc}, %{n: nt}) when nc < 2 or nt < 2, do: nil

  def cuped(c, t) do
    rows =
      for k <- 0..(length(c.sy) - 1)//1 do
        a = GB.statistic(%{type: "mean", cuped: true}, dim(c, k))
        b = GB.statistic(%{type: "mean", cuped: true}, dim(t, k))
        {a, b, theta} = GB.adjust(a, b)
        se = :math.sqrt(max(GB.variance(a), 0.0) / c.n + max(GB.variance(b), 0.0) / t.n)
        {GB.mean(b) - GB.mean(a), se, theta}
      end

    %{
      delta: Enum.map(rows, &elem(&1, 0)),
      se: Enum.map(rows, &elem(&1, 1)),
      theta: Enum.map(rows, &elem(&1, 2))
    }
  end

  defp dim(s, k),
    do: %{
      n: s.n,
      sum_y: Enum.at(s.sy, k),
      sum_y2: Enum.at(s.syy, k),
      sum_x: Enum.at(s.sx, k),
      sum_x2: Enum.at(s.sxx, k),
      sum_xy: Enum.at(s.sxy, k)
    }

  @doc "The unadjusted difference of post-period means (`Σy / n`) of `t` and `c`; nil without units."
  @spec naive(%{n: non_neg_integer(), sy: [float()]}, %{n: non_neg_integer(), sy: [float()]}) ::
          [float()] | nil
  def naive(%{n: nc}, %{n: nt}) when nc == 0 or nt == 0, do: nil
  def naive(c, t), do: Enum.zip_with(t.sy, c.sy, &(&1 / t.n - &2 / c.n))

  # ---- observational ----

  @doc """
  The weighted DiD of arms `t` and `c`, each `%{kept, sw, sw2, swd, sw2d, sw2dd}` (`Ket.Policies.SQL.ipw/3` rows
  summed); nil when an arm has fewer than 2 kept units.
  """
  @spec ipw(map(), map(), number()) :: estimate() | nil
  def ipw(c, t, inflate \\ 1.5)
  def ipw(%{kept: kc}, %{kept: kt}, _inflate) when kc < 2 or kt < 2, do: nil

  def ipw(c, t, inflate) do
    {mc, vc} = weighted(c)
    {mt, vt} = weighted(t)

    %{
      delta: Enum.zip_with(mt, mc, &(&1 - &2)),
      se: Enum.zip_with(vt, vc, &(inflate * :math.sqrt(&1 + &2)))
    }
  end

  defp weighted(%{sw: sw, sw2: sw2} = s) do
    mu = Enum.map(s.swd, &(&1 / sw))

    var =
      [mu, s.sw2d, s.sw2dd]
      |> Enum.zip_with(fn [m, a, b] -> max(b - 2 * m * a + m * m * sw2, 0.0) / (sw * sw) end)

    {mu, var}
  end

  @doc "Adds `ipw/3` arm sums."
  @spec add_ipw(map(), map()) :: map()
  def add_ipw(a, b),
    do: %{
      n: a.n + b.n,
      kept: a.kept + b.kept,
      sw: a.sw + b.sw,
      sw2: a.sw2 + b.sw2,
      swd: plus(a.swd, b.swd),
      sw2d: plus(a.sw2d, b.sw2d),
      sw2dd: plus(a.sw2dd, b.sw2dd),
      sy: plus(a.sy, b.sy)
    }

  # ---- shrinkage ----

  @doc "The prior variance per dim from global estimates (`max(0, mean(Δ² − se²))`); zeros without estimates."
  @spec tau2([estimate()], non_neg_integer()) :: [float()]
  def tau2([], d), do: List.duplicate(0.0, d)

  def tau2(estimates, _d) do
    estimates
    |> Enum.map(fn e -> Enum.zip_with(e.delta, e.se, &(&1 * &1 - &2 * &2)) end)
    |> Enum.zip_with(&max(Enum.sum(&1) / length(&1), 0.0))
  end

  @doc "Shrinks an estimate with prior variances `tau2`: `%{delta, factor}` (factor 1 where se is 0)."
  @spec shrink(estimate(), [float()]) :: %{delta: [float()], factor: [float()]}
  def shrink(e, tau2) do
    factor =
      Enum.zip_with(e.se, tau2, fn se, t ->
        if se == 0, do: 1.0, else: t / (t + se * se)
      end)

    %{delta: Enum.zip_with(e.delta, factor, &(&1 * &2)), factor: factor}
  end

  @doc "A cluster's delta shrunk toward the global one by its unit count `n` (the smaller arm): `{delta, w}`."
  @spec toward([float()], [float()], non_neg_integer()) :: {[float()], float()}
  def toward(cluster, global, n) do
    w = n / (n + @cluster_prior)
    {Enum.zip_with(cluster, global, &(w * &1 + (1 - w) * &2)), w}
  end

  @doc "The minimum detectable effect per dim at the current standard errors (two-sided 5 %, power 80 %)."
  @spec mde([float()]) :: [float()]
  def mde(se), do: Enum.map(se, &(@mde_z * &1))

  # ---- heterogeneity ----

  @doc """
  Cochran's Q of per-cluster estimates (`[%{delta, se}]`, raw): `%{"q" => [per dim], "df", "p", "clusters"}`, or
  nil with fewer than 2 estimates. Dims where fewer than 2 clusters have `se > 0` add nothing.
  """
  @spec heterogeneity([estimate()]) :: map() | nil
  def heterogeneity(ests) when length(ests) < 2, do: nil

  def heterogeneity(ests) do
    per_dim =
      ests
      |> Enum.map(fn e -> Enum.zip(e.delta, e.se) end)
      |> Enum.zip_with(&cochran/1)

    q = Enum.sum(Enum.map(per_dim, &elem(&1, 0)))
    df = Enum.sum(Enum.map(per_dim, &elem(&1, 1)))

    %{
      "q" => Enum.map(per_dim, &elem(&1, 0)),
      "df" => df,
      "p" => if(df > 0, do: Dist.chi2_sf(q, df), else: 1.0),
      "clusters" => length(ests)
    }
  end

  # one dim: {Q, df} over the points with se > 0
  defp cochran(col) do
    pts = for {d, se} <- col, se > 0, do: {d, 1 / (se * se)}

    if length(pts) < 2 do
      {0.0, 0}
    else
      sw = pts |> Enum.map(&elem(&1, 1)) |> Enum.sum()
      mean = Enum.sum(for {d, w} <- pts, do: d * w) / sw
      {Enum.sum(for {d, w} <- pts, do: w * (d - mean) * (d - mean)), length(pts) - 1}
    end
  end

  # ---- SRM ----

  @doc "SRM p-value of explore units per listed variant against equal shares (1.0 without explore units)."
  @spec srm([non_neg_integer()]) :: float()
  def srm(counts), do: GB.srm(counts, List.duplicate(1.0, length(counts)))
end
