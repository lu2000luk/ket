defmodule Ket.Policies.Score do
  @moduledoc """
  Scoring of policy assignments (05 §8.6.2). Pure: `build/6` turns a fit's deltas and computed targets into the
  model's scorers, `compile/1` + `scores/3` + `pick/3` score one vector (explain, preview; the assignment run does
  the same in ClickHouse, `Ket.Policies.Assign`).

  An assignment `a` sets one variant per candidate flag; its changes are the flags not at their control. Δ_a is the
  sum of its variants' deltas (additive in v1), se_a² the sum of their se², λ_a the sum of their costs. A target j is
  `%{"weight" => α_j, "t" => [D], "m" => [D]}` (`m_jk` = 1 where the target defines dim k), `w` the dim weights.

    * `sq_euclidean`: S(a; v) = Σ_j α_j Σ_k w_k m_jk (v_k + Δ_ak − t_jk)² + λ_a, so the gain over control is linear:
      G_a(v) = S(control; v) − S(a; v) = −β_a·v − c_a with β_ak = 2 W_k Δ_ak, c_a = Σ_k (W_k Δ_ak² − 2 Δ_ak T_k) + λ_a,
      W_k = w_k Σ_j α_j m_jk, T_k = w_k Σ_j α_j m_jk t_jk. σ_a(v)² = Σ_k (∂G/∂Δ_ak)² se_ak² is the square of an affine
      map: Σ_k (A_ak v_k + B_ak)² with A = 2 se W, B = 2 se (W Δ − T). A scorer stores `beta`, `c`, `sa`, `sb`.
    * `cosine`: S(a; v) = Σ_j α_j (1 − cos_j(v + Δ_a)) + λ_a, cos_j weighted by u_jk = w_k m_jk (a zero norm gives
      0); σ from the gradient of G at v + Δ_a. No linear shortcut: a scorer stores `delta`, `se`, `lambda` and the
      targets go with the model (`meta.targets`).

  The scorer set (at most #{64} assignments): every combination when there are at most 64, else, per seed (the
  population mean vector and each cluster's), the greedy path from control (add the single flag change that grows G
  most while G grows) plus the single changes ranked by their best seed gain. Only exploitable variants take part.
  With clusters, every assignment gets a scorer per cluster that has an exploitable cluster delta (the cluster's
  delta where exploitable, else the global one) and one global scorer (`cluster` 0) for the other users; per-cluster
  scorers are dropped (global ones serve) beyond about #{500_000} stored floats (B7).

  A user is served the scorer with the largest G among those with G > 0 and G > z·σ (`min_margin_z`), else control.
  """

  @max_assignments 64
  @max_floats 500_000

  @type prep :: %{
          distance: String.t(),
          w: [float()],
          targets: [map()],
          big_w: [float()],
          big_t: [float()]
        }

  # ---- build ----

  @doc """
  The scorers of a fit: `definition` (normalized), `controls` (`%{flag => variant}`), `deltas` (the model's
  `deltas`), `dims` (dim names), `targets` (computed, `Ket.Policies.Targets`) and `seeds` (`[{cluster, vec}]`,
  cluster 0 = the population mean). Returns `{scorers, meta}`; `meta` is what `compile/2` needs besides the
  scorers (`distance`, `flags`, `controls`, `w`, `targets` (the usable ones), `clusters`) plus `skipped` (targets
  left out and why), `assignments` and `reason` (why the set is empty: `no_targets`, `no_exploitable_variant`).
  """
  @spec build(map(), map(), map(), [String.t()], [map()], [{non_neg_integer(), [float()]}]) ::
          {[map()], map()}
  def build(definition, controls, deltas, dims, targets, seeds) do
    p = prep(definition, targets, dims)
    flags = Enum.map(definition["candidates"], & &1["flag"])
    opts = options(definition, controls, deltas)
    own = own_clusters(definition, opts)

    meta = %{
      "distance" => p.distance,
      "flags" => flags,
      "controls" => controls,
      "w" => p.w,
      "targets" => p.targets,
      "skipped" =>
        for(t <- targets, not is_list(t["t"]), do: Map.take(t, ["key", "kind", "skipped"]))
    }

    cond do
      p.targets == [] ->
        {[], Map.merge(meta, %{"clusters" => [0], "assignments" => 0, "reason" => "no_targets"})}

      Enum.all?(opts, fn {_f, vs} -> vs == [] end) ->
        {[],
         Map.merge(meta, %{
           "clusters" => [0],
           "assignments" => 0,
           "reason" => "no_exploitable_variant"
         })}

      true ->
        set = assignments(p, opts, seeds, own)
        clusters = fit_clusters([0 | own], length(set), length(dims), p.distance)

        scorers =
          for c <- clusters, changes <- set do
            eff = effect(changes, c, opts)
            full = Map.merge(controls, Map.new(changes))
            base = %{"assignment" => full, "key" => key(flags, full), "cluster" => c}
            Map.merge(base, stored(p, eff))
          end

        {scorers,
         Map.merge(meta, %{
           "clusters" => clusters,
           "assignments" => length(set),
           "dropped_clusters" => length(own) + 1 - length(clusters)
         })}
    end
  end

  @doc "The assignment key: the variants in candidate order joined by `|`."
  @spec key([String.t()], map()) :: String.t()
  def key(flags, assignment), do: Enum.map_join(flags, "|", &Map.get(assignment, &1, ""))

  # the metric: dim weights, the usable targets, W and T
  defp prep(definition, targets, dims) do
    weights = definition["dim_weights"] || %{}
    w = Enum.map(dims, &((weights[&1] || 1.0) * 1.0))
    metric(definition["distance"] || "sq_euclidean", w, targets)
  end

  defp metric(distance, w, targets) do
    ts = for t <- targets, is_list(t["t"]), do: t
    zero = List.duplicate(0.0, length(w))

    big_w =
      Enum.reduce(ts, zero, fn t, acc ->
        Enum.zip_with([acc, t["m"], w], fn [a, m, wk] -> a + wk * t["weight"] * m end)
      end)

    big_t =
      Enum.reduce(ts, zero, fn t, acc ->
        Enum.zip_with([acc, t["m"], t["t"], w], fn [a, m, tk, wk] ->
          a + wk * t["weight"] * m * tk
        end)
      end)

    %{distance: distance, w: w, targets: ts, big_w: big_w, big_t: big_t}
  end

  # per flag (candidate order): the exploitable non-control variants with their global and cluster effects
  defp options(definition, controls, deltas) do
    for c <- definition["candidates"] do
      f = c["flag"]
      cost = c["cost"] || %{}

      vs =
        for v <- c["variants"],
            v != controls[f],
            e = get_in(deltas, [f, v]),
            usable?(e),
            do: option(v, e, cost)

      {f, vs}
    end
  end

  defp usable?(e), do: is_map(e) and e["exploitable"] == true and is_list(e["delta"])

  defp option(v, e, cost) do
    %{
      variant: v,
      delta: e["delta"],
      se: se(e["se"], e["delta"]),
      cost: (cost[v] || 0.0) * 1.0,
      clusters:
        for(
          {j, ce} <- e["clusters"] || %{},
          usable?(ce),
          into: %{},
          do: {String.to_integer(j), %{delta: ce["delta"], se: se(ce["se"], ce["delta"])}}
        )
    }
  end

  defp se(l, _delta) when is_list(l), do: Enum.map(l, &((&1 || 0.0) * 1.0))
  defp se(_, delta), do: List.duplicate(0.0, length(delta))

  defp own_clusters(%{"use_clusters" => true}, opts) do
    opts
    |> Enum.flat_map(fn {_f, vs} -> Enum.flat_map(vs, &Map.keys(&1.clusters)) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp own_clusters(_definition, _opts), do: []

  # cluster 0 always; per-cluster scorers while the stored floats stay under the cap
  defp fit_clusters(clusters, n, d, distance) do
    per = n * d * if(distance == "cosine", do: 2, else: 3)
    keep = max(1, div(@max_floats, max(per, 1)))
    Enum.take(clusters, keep)
  end

  # Δ, se² and λ of a set of changes `[{flag, variant}]` for users of cluster `c`
  defp effect(changes, c, opts) do
    by = Map.new(opts, fn {f, vs} -> {f, Map.new(vs, &{&1.variant, &1})} end)

    Enum.reduce(changes, nil, fn {f, v}, acc ->
      o = by[f][v]

      {delta, se} =
        if(o.clusters[c], do: {o.clusters[c].delta, o.clusters[c].se}, else: {o.delta, o.se})

      se2 = Enum.map(se, &(&1 * &1))

      case acc do
        nil -> %{delta: delta, se2: se2, lambda: o.cost}
        a -> %{delta: add(a.delta, delta), se2: add(a.se2, se2), lambda: a.lambda + o.cost}
      end
    end)
  end

  defp add(a, b), do: Enum.zip_with(a, b, &(&1 + &2))

  defp stored(%{distance: "cosine"}, eff),
    do: %{"delta" => eff.delta, "se" => Enum.map(eff.se2, &:math.sqrt/1), "lambda" => eff.lambda}

  defp stored(p, eff) do
    se = Enum.map(eff.se2, &:math.sqrt/1)

    %{
      "beta" => Enum.zip_with(p.big_w, eff.delta, &(2 * &1 * &2)),
      "c" =>
        Enum.sum(
          Enum.zip_with([p.big_w, p.big_t, eff.delta], fn [wk, tk, d] ->
            wk * d * d - 2 * d * tk
          end)
        ) + eff.lambda,
      "sa" => Enum.zip_with(se, p.big_w, &(2 * &1 * &2)),
      "sb" =>
        Enum.zip_with([se, p.big_w, eff.delta, p.big_t], fn [s, wk, d, tk] ->
          2 * s * (wk * d - tk)
        end)
    }
  end

  # ---- the assignment set ----

  defp assignments(p, opts, seeds, own) do
    total = Enum.reduce(opts, 1, fn {_f, vs}, acc -> acc * (length(vs) + 1) end) - 1

    if total <= @max_assignments,
      do: combinations(opts),
      else: greedy_set(p, opts, seeds, own)
  end

  # every combination, odometer order over the candidates (control first per flag), all-control left out
  defp combinations(opts) do
    opts
    |> Enum.reduce([[]], fn {f, vs}, acc ->
      for prefix <- acc,
          choice <- [nil | Enum.map(vs, & &1.variant)],
          do: extend(prefix, f, choice)
    end)
    |> Enum.reject(&(&1 == []))
  end

  defp extend(prefix, _f, nil), do: prefix
  defp extend(prefix, f, choice), do: prefix ++ [{f, choice}]

  defp greedy_set(p, opts, seeds, own) do
    seeds = if seeds == [], do: [{0, List.duplicate(0.0, length(p.w))}], else: seeds
    seeds = for {c, v} <- seeds, do: {if(c in own, do: c, else: 0), v}
    paths = Enum.flat_map(seeds, fn {c, v} -> greedy(p, opts, c, v, [], 0.0) end)
    singles = for {f, vs} <- opts, o <- vs, do: [{f, o.variant}]

    ranked =
      Enum.sort_by(
        singles,
        fn ch -> -Enum.max(for({c, v} <- seeds, do: gain(p, effect(ch, c, opts), v))) end
      )

    (paths ++ ranked)
    |> Enum.map(&Enum.sort/1)
    |> Enum.uniq()
    |> Enum.take(@max_assignments)
    |> Enum.map(&in_order(&1, opts))
  end

  defp in_order(changes, opts) do
    idx = opts |> Enum.with_index() |> Map.new(fn {{f, _}, i} -> {f, i} end)
    Enum.sort_by(changes, fn {f, _} -> idx[f] end)
  end

  # every prefix of the greedy path from control at seed v
  defp greedy(p, opts, c, v, cur, g) do
    used = MapSet.new(cur, &elem(&1, 0))

    best =
      for {f, vs} <- opts, not MapSet.member?(used, f), o <- vs do
        ch = cur ++ [{f, o.variant}]
        {gain(p, effect(ch, c, opts), v), ch}
      end
      |> Enum.max_by(&elem(&1, 0), fn -> nil end)

    case best do
      {g2, ch} when g2 > g -> [ch | greedy(p, opts, c, v, ch, g2)]
      _ -> []
    end
  end

  # ---- exact gain and σ (both distances) ----

  @doc "G_a(v) = S(control; v) − S(a; v), computed directly (not from the linear form)."
  @spec gain(prep(), map(), [float()]) :: float()
  def gain(%{distance: "cosine"} = p, eff, v) do
    x = add(v, eff.delta)
    Enum.sum(for(t <- p.targets, do: t["weight"] * (cos(p, t, x) - cos(p, t, v)))) - eff.lambda
  end

  def gain(p, eff, v) do
    Enum.sum(
      for t <- p.targets do
        t["weight"] *
          Enum.sum(
            Enum.zip_with([p.w, t["m"], t["t"], v, eff.delta], fn [w, m, tk, vk, d] ->
              w * m * ((vk - tk) ** 2 - (vk + d - tk) ** 2)
            end)
          )
      end
    ) - eff.lambda
  end

  @doc "σ_a(v): the delta method over the per-dim se of Δ_a."
  @spec sigma(prep(), map(), [float()]) :: float()
  def sigma(%{distance: "cosine"} = p, eff, v) do
    x = add(v, eff.delta)
    grad = cos_grad(p, x)
    :math.sqrt(Enum.sum(Enum.zip_with(grad, eff.se2, &(&1 * &1 * &2))))
  end

  def sigma(p, eff, v) do
    Enum.zip_with([p.big_w, p.big_t, v, eff.delta, eff.se2], fn [wk, tk, vk, d, s2] ->
      g = 2 * (wk * (vk + d) - tk)
      g * g * s2
    end)
    |> Enum.sum()
    |> :math.sqrt()
  end

  defp cos(p, t, x) do
    u = Enum.zip_with(p.w, t["m"], &(&1 * &2))
    num = Enum.sum(Enum.zip_with([u, x, t["t"]], fn [a, b, c] -> a * b * c end))
    nx = :math.sqrt(Enum.sum(Enum.zip_with(u, x, &(&1 * &2 * &2))))
    nt = :math.sqrt(Enum.sum(Enum.zip_with(u, t["t"], &(&1 * &2 * &2))))
    if nx == 0 or nt == 0, do: 0.0, else: num / (nx * nt)
  end

  # ∂G/∂x_k = Σ_j α_j (u_jk t_jk / (|x|_j |t|_j) − cos_j u_jk x_k / |x|_j²)
  defp cos_grad(p, x) do
    zero = List.duplicate(0.0, length(x))

    Enum.reduce(p.targets, zero, fn t, acc -> add(acc, cos_term(p, t, x)) end)
  end

  defp cos_term(p, t, x) do
    u = Enum.zip_with(p.w, t["m"], &(&1 * &2))
    nx = :math.sqrt(Enum.sum(Enum.zip_with(u, x, &(&1 * &2 * &2))))
    nt = :math.sqrt(Enum.sum(Enum.zip_with(u, t["t"], &(&1 * &2 * &2))))
    c = if nx == 0 or nt == 0, do: nil, else: cos(p, t, x)

    Enum.zip_with([u, x, t["t"]], fn [uk, xk, tk] ->
      if c, do: t["weight"] * (uk * tk / (nx * nt) - c * uk * xk / (nx * nx)), else: 0.0
    end)
  end

  # ---- one vector against a stored model ----

  @doc """
  A model's scorers in the form `scores/3` reads: `%{distance, flags, controls, keys, assignments, by_cluster,
  prep}` from the `scorers` column and `diagnostics["scoring"]`.
  """
  @spec compile([map()], map()) :: map()
  def compile(scorers, meta) do
    meta = meta || %{}
    distance = meta["distance"] || "sq_euclidean"
    p = metric(distance, Enum.map(meta["w"] || [], &(&1 * 1.0)), meta["targets"] || [])
    by = Enum.group_by(scorers || [], & &1["cluster"])
    global = Map.get(by, 0, [])

    %{
      distance: distance,
      flags: meta["flags"] || [],
      controls: meta["controls"] || %{},
      keys: Enum.map(global, & &1["key"]),
      assignments: Enum.map(global, & &1["assignment"]),
      by_cluster: by,
      prep: p
    }
  end

  @doc """
  The weighted squared target distance of a model's targets as per-dim terms (05 §8.6.5 `$policy_distance`):
  `S(v) = Σ_k (a_k v_k² − 2 b_k v_k) + c` with `a_k = w_k Σ_j α_j m_jk`, `b_k = w_k Σ_j α_j m_jk t_jk`,
  `c = Σ_j α_j Σ_k w_k m_jk t_jk²`; `a` is `[]` without usable targets. shortcut: cosine policies are judged on
  the same squared distance (a proxy either way; the owner's outcome metrics decide).
  """
  @spec distance(map() | nil) :: %{a: [float()], b: [float()], c: float()}
  def distance(meta) do
    meta = meta || %{}
    p = metric("sq_euclidean", Enum.map(meta["w"] || [], &(&1 * 1.0)), meta["targets"] || [])

    c =
      Enum.sum(
        for t <- p.targets, {m, tk, wk} <- Enum.zip([t["m"], t["t"], p.w]) do
          t["weight"] * wk * m * tk * tk
        end
      )

    if p.targets == [],
      do: %{a: [], b: [], c: 0.0},
      else: %{a: p.big_w, b: p.big_t, c: c * 1.0}
  end

  @doc "Every scorer's `%{assignment, key, margin, sigma}` for vector `v` of cluster `cluster` (scorer order)."
  @spec scores(map(), [number()], non_neg_integer()) :: [map()]
  def scores(compiled, v, cluster) do
    list = Map.get(compiled.by_cluster, cluster) || Map.get(compiled.by_cluster, 0, [])
    v = Enum.map(v, &(&1 * 1.0))
    Enum.map(list, &score_one(compiled, &1, v))
  end

  defp score_one(%{distance: "cosine"} = c, s, v) do
    eff = %{delta: s["delta"], se2: Enum.map(s["se"], &(&1 * &1)), lambda: s["lambda"]}
    out(s, gain(c.prep, eff, v), sigma(c.prep, eff, v))
  end

  defp score_one(_c, s, v) do
    g = -dot(s["beta"], v) - s["c"]
    sg = Enum.zip_with([s["sa"], s["sb"], v], fn [a, b, x] -> (a * x + b) ** 2 end)
    out(s, g, :math.sqrt(Enum.sum(sg)))
  end

  defp out(s, g, sigma),
    do: %{assignment: s["assignment"], key: s["key"], margin: g, sigma: sigma}

  defp dot(a, b), do: Enum.sum(Enum.zip_with(a, b, &(&1 * &2)))

  @doc "The served score: the largest margin with margin > 0 and margin > z·σ (first on ties), else nil (control)."
  @spec pick([map()], number(), [String.t()]) :: map() | nil
  def pick(scores, z, exclude_keys \\ []) do
    scores
    |> Enum.filter(&(&1.margin > 0 and &1.margin > z * &1.sigma and &1.key not in exclude_keys))
    |> Enum.reduce(nil, fn s, best ->
      if best == nil or s.margin > best.margin, do: s, else: best
    end)
  end
end
