defmodule Ket.Policies.SQL do
  @moduledoc """
  The ClickHouse side of policy delta fits (05 §8.6.3): sufficient statistics per (flag, variant, cluster, source),
  never per-unit rows to Elixir (except the ≤ 100k propensity sample of `sample/3`).

  Units: per canonical user and candidate flag, the first usable exposure in `flag_exposures` (rows of every reason
  but `ERROR`/`UNVERIFIED`/`STATIC`/`CACHED`) gives the variant and `t0`; a unit that saw two variants is excluded
  and counted, so is one whose first exposure was policy-served (reason `POLICY`, or a `POLICY*` detail: the
  feedback loop). Source of a unit (`kind`): 1 randomized (reason `SPLIT` through an explore arm, rule id
  `…#explore`, or with an `experiment_id`; legacy rows without a reason count by the same rule), 2 non-random
  (every other usable reason: targeting, targets, overrides, hooks, rollout splits without an experiment, defaults),
  3 policy-served. Only units whose `t0` day is in `[today − 15 − lookback_days, today − 15)` count, so the whole
  post window is in the past.

  Per unit: the pre vector over `[t0 − 28 d, t0)` and the post vector over `[t0 + 2 d, t0 + 16 d)`
  (`Ket.Behavior.Compute.windowed/4`, the fit's one space model, so versions are never mixed) and the pre-period
  cluster. Then per group `n, Σy, Σy², Σx, Σx², Σxy` per dim (`sumForEach`, y = post, x = pre), explore units and the
  `t0` day range.

  shortcut: the CTE chain is inlined at every reference (ClickHouse has no materialized CTE), so
  `flag_exposures` is scanned once per reference; stage units into a temporary table if B3 says so.
  """
  alias Ket.Behavior.Compute

  @zero "toUUID('00000000-0000-0000-0000-000000000000')"
  @pre 28
  @burn 2
  @post 16
  @settle 15
  @kind """
  multiIf(reason = 'POLICY' OR startsWith(reason_detail, 'POLICY'), 3,
    reason IN ('ERROR', 'UNVERIFIED', 'STATIC', 'CACHED'), 0,
    reason IN ('SPLIT', '') AND (experiment_id != #{@zero} OR endsWith(rule_id, '#explore')), 1, 2)
  """

  @type ctx :: Compute.ctx()
  @type spec :: %{
          flags: [String.t()],
          variants: [[String.t()]],
          sources: [1 | 2],
          stats: map(),
          clusters: boolean(),
          today: Date.t(),
          lookback_days: pos_integer()
        }

  @doc "The fit windows: `t0` days `[t0_from, t0_to)`, the exposure and event scan ranges, the per-unit offsets."
  @spec windows(Date.t(), pos_integer()) :: map()
  def windows(today, lookback) do
    thi = Date.add(today, -@settle)
    tlo = Date.add(thi, -lookback)

    %{
      t0_from: tlo,
      t0_to: thi,
      scan_from: Date.add(tlo, -@pre),
      scan_to: Date.add(today, 1),
      pre_days: @pre,
      burn_in_days: @burn,
      post_days: @post - @burn
    }
  end

  @doc """
  Sufficient statistics: rows `%{g, variant, c, kind, n, sy, syy, sx, sxx, sxy, ne, dmin, dmax}` (`g` the 1-based
  flag index, lists per dim, `ne` units from an explore arm, `dmin`/`dmax` the `t0` days).
  """
  @spec stats(ctx(), spec()) :: {:ok, [map()]} | {:error, Ket.Error.t()}
  def stats(ctx, spec) do
    {with, params} = base(ctx, spec)

    sql = """
    WITH #{with}
    SELECT g, variant, c, kind, count() AS n, sumForEach(y) AS sy, sumForEach(arrayMap(v -> v * v, y)) AS syy,
      sumForEach(x) AS sx, sumForEach(arrayMap(v -> v * v, x)) AS sxx,
      sumForEach(arrayMap((a, b) -> a * b, x, y)) AS sxy, countIf(explore = 1) AS ne, min(d0) AS dmin,
      max(d0) AS dmax
    FROM jp
    GROUP BY g, variant, c, kind
    ORDER BY g, variant, c, kind
    """

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params) do
      {:ok,
       Enum.map(rows, fn [g, v, c, k, n, sy, syy, sx, sxx, sxy, ne, dmin, dmax] ->
         %{
           g: g,
           variant: v,
           c: c,
           kind: k,
           n: n,
           sy: sy,
           syy: syy,
           sx: sx,
           sxx: sxx,
           sxy: sxy,
           ne: ne,
           dmin: dmin,
           dmax: dmax
         }
       end)}
    end
  end

  @doc """
  Units of the window left out, per flag index: `multi_exposed`, `policy_served`, `non_random` (in randomized
  mode) and `unlisted_variant` (a variant the candidate does not list).
  """
  @spec exclusions(ctx(), spec()) :: {:ok, %{pos_integer() => map()}} | {:error, Ket.Error.t()}
  def exclusions(ctx, spec) do
    {with, params} = exposures(ctx, spec)

    sql = """
    WITH #{with}
    SELECT g, countIf(nv > 1), countIf(nv = 1 AND ukind = 3),
      countIf(nv = 1 AND ukind != 3 AND NOT has({ps:Array(UInt8)}, ukind)),
      countIf(nv = 1 AND has({ps:Array(UInt8)}, ukind)
        AND NOT has(arrayElement({pv:Array(Array(String))}, g), variant))
    FROM un
    WHERE toDate(t0) >= {tlo:Date} AND toDate(t0) < {thi:Date}
    GROUP BY g
    """

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params) do
      {:ok,
       Map.new(rows, fn [g, m, p, nr, uv] ->
         {g, %{multi_exposed: m, policy_served: p, non_random: nr, unlisted_variant: uv}}
       end)}
    end
  end

  @doc """
  The propensity sample: up to `per` units of each flag index in `gs` (deterministic, by `cityHash64`), rows
  `{g, variant, c, x}` with the pre vector `x`.
  """
  @spec sample(ctx(), spec(), [pos_integer()], pos_integer()) ::
          {:ok, [{pos_integer(), String.t(), non_neg_integer(), [float()]}]}
          | {:error, Ket.Error.t()}
  def sample(ctx, spec, gs, per) when is_integer(per) and per > 0 do
    {with, params} = base(ctx, spec)

    sql = """
    WITH #{with}
    SELECT g, variant, c, x FROM jp
    WHERE has({sg:Array(UInt32)}, g)
    ORDER BY cityHash64(u, g), u
    LIMIT #{per} BY g
    """

    params = Map.put(params, "sg", gs)

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params),
         do: {:ok, Enum.map(rows, &List.to_tuple/1)}
  end

  @doc """
  Inverse-propensity-weighted difference-in-differences sums for each comparison `%{g, treated, control, weights,
  intercept}` (1-based index `ci` in the list): per `(ci, t, c)` (t = 1 treated) `n`, `kept` (propensity in
  `[0.05, 0.95]`), and over kept units with `w = 1/p` (treated) or `1/(1 − p)`: `sw`, `sw2`, and per dim of
  `d = post − pre` `swd`, `sw2d`, `sw2dd`; `sy_t` (Σ post, every unit) for the naive comparison.
  """
  @spec ipw(ctx(), spec(), [map()]) :: {:ok, [map()]} | {:error, Ket.Error.t()}
  def ipw(ctx, spec, comparisons) do
    {with, params} = base(ctx, spec)
    k = clusters_k(spec)

    cov =
      if k > 0,
        do: "arrayConcat(x, arrayMap(j -> toFloat64(c = j), range(1, #{k + 1})))",
        else: "x"

    sql = """
    WITH #{with},
    cmp AS (
      SELECT ci, c, toUInt8(variant = arrayElement({cx:Array(String)}, ci)) AS t,
        arrayMap((a, b) -> b - a, x, y) AS d, y,
        1 / (1 + exp(-(arraySum(arrayMap((a, b) -> a * b, #{cov}, arrayElement({cb:Array(Array(Float64))}, ci)))
          + arrayElement({cb0:Array(Float64)}, ci)))) AS ps
      FROM jp
      ARRAY JOIN arrayFilter(i -> arrayElement({cg:Array(UInt32)}, i) = g
        AND (arrayElement({cx:Array(String)}, i) = variant OR arrayElement({cc:Array(String)}, i) = variant),
        range(1, length({cg:Array(UInt32)}) + 1)) AS ci
    )
    SELECT ci, t, c, count() AS n, countIf(keep) AS kept, sum(if(keep, w, 0)) AS sw,
      sum(if(keep, w * w, 0)) AS sw2, sumForEach(arrayMap(v -> if(keep, w * v, 0), d)) AS swd,
      sumForEach(arrayMap(v -> if(keep, w * w * v, 0), d)) AS sw2d,
      sumForEach(arrayMap(v -> if(keep, w * w * v * v, 0), d)) AS sw2dd, sumForEach(y) AS sy
    FROM (
      SELECT ci, t, c, d, y, ps >= 0.05 AND ps <= 0.95 AS keep, if(t = 1, 1 / ps, 1 / (1 - ps)) AS w FROM cmp
    )
    GROUP BY ci, t, c
    ORDER BY ci, t, c
    """

    params =
      Map.merge(params, %{
        "cg" => Enum.map(comparisons, & &1.g),
        "cx" => Enum.map(comparisons, & &1.treated),
        "cc" => Enum.map(comparisons, & &1.control),
        "cb" => Enum.map(comparisons, & &1.weights),
        "cb0" => Enum.map(comparisons, & &1.intercept)
      })

    with {:ok, %{rows: rows}} <- Compute.query(ctx, sql, params) do
      {:ok,
       Enum.map(rows, fn [ci, t, c, n, kept, sw, sw2, swd, sw2d, sw2dd, sy] ->
         %{
           ci: ci,
           t: t,
           c: c,
           n: n,
           kept: kept,
           sw: sw,
           sw2: sw2,
           swd: swd,
           sw2d: sw2d,
           sw2dd: sw2dd,
           sy: sy
         }
       end)}
    end
  end

  @doc "The number of clusters the fit uses (0 when off or the space has none)."
  @spec clusters_k(spec()) :: non_neg_integer()
  def clusters_k(%{clusters: true, stats: %{"clusters" => %{"centroids" => cents}}})
      when is_list(cents),
      do: length(cents)

  def clusters_k(_spec), do: 0

  # ---- the CTE chain ----

  defp exposures(ctx, spec) do
    %{database: db, canon_fn: canon} = ctx
    w = windows(spec.today, spec.lookback_days)

    sql = """
    ex AS (
      SELECT u, g, var, min(f0) AS f, argMin(k0, f0) AS kind, argMin(e0, f0) AS explore FROM (
        SELECT #{canon}(user_id) AS u, toUInt32(indexOf({pf:Array(String)}, flag_key)) AS g, variant AS var,
          first_ts AS f0, toUInt8(#{@kind}) AS k0,
          toUInt8(endsWith(rule_id, '#explore') AND experiment_id = #{@zero}) AS e0
        FROM #{db}.flag_exposures
        WHERE env_id = {env:UUID} AND flag_key IN {pf:Array(String)} AND user_id != #{@zero}
          AND day >= {xlo:Date} AND day < {xhi:Date}
      ) WHERE k0 > 0
      GROUP BY u, g, var
    ),
    un AS (
      SELECT u, g, argMin(var, f) AS variant, min(f) AS t0, uniqExact(var) AS nv, argMin(kind, f) AS ukind,
        argMin(explore, f) AS uexplore
      FROM ex GROUP BY u, g
    )
    """

    params = %{
      "env" => ctx.env_id,
      "pf" => spec.flags,
      "pv" => spec.variants,
      "ps" => spec.sources,
      "xlo" => w.scan_from,
      "xhi" => w.scan_to,
      "tlo" => w.t0_from,
      "thi" => w.t0_to
    }

    {sql, params}
  end

  defp base(ctx, spec) do
    {ex, params} = exposures(ctx, spec)
    w = windows(spec.today, spec.lookback_days)

    {vecs, vparams} =
      Compute.windowed(spec.stats, ctx, "wunits", %{lo: w.scan_from, hi: w.scan_to})

    cluster = if clusters_k(spec) > 0, do: "p.pc", else: "toUInt16(0)"

    sql = """
    #{ex},
    units AS (
      SELECT u, g, variant, toDate(t0) AS d0, ukind AS kind, uexplore AS explore FROM un
      WHERE nv = 1 AND has({ps:Array(UInt8)}, ukind) AND has(arrayElement({pv:Array(Array(String))}, g), variant)
        AND toDate(t0) >= {tlo:Date} AND toDate(t0) < {thi:Date}
    ),
    wunits AS (
      SELECT u, toUInt32(g * 2 + w) AS wk, if(w = 0, d0 - #{@pre}, d0 + #{@burn}) AS s,
        if(w = 0, d0, d0 + #{@post}) AS e
      FROM units ARRAY JOIN [0, 1] AS w
    ),
    vecs AS (#{vecs}),
    jp AS (
      SELECT p.u AS u, p.g AS g, q.variant AS variant, q.kind AS kind, q.explore AS explore, q.d0 AS d0,
        #{cluster} AS c, p.x AS x, p.y AS y
      FROM (
        SELECT u, toUInt32(intDiv(wk, 2)) AS g, anyIf(vec, wk % 2 = 0) AS x, anyIf(vec, wk % 2 = 1) AS y,
          anyIf(cl, wk % 2 = 0) AS pc
        FROM vecs GROUP BY u, g
      ) AS p
      INNER JOIN units AS q ON q.u = p.u AND q.g = p.g
    )
    """

    {sql, Map.merge(vparams, params)}
  end
end
