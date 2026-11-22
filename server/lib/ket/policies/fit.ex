defmodule Ket.Policies.Fit do
  @moduledoc """
  One delta fit of a policy (05 §8.6.3): the ClickHouse statistics (`Ket.Policies.SQL`), the estimators
  (`Ket.Policies.Deltas`) and, for `delta_source: observational`, the propensity models (`Ket.Behavior.Kernels`
  L2 logistic regression on a ≤ 100k sample). Returns the `policy_models` columns; `Ket.Policies` stores them.

  Per candidate flag and non-control variant (the comparison against the flag's control):

    * randomized units only (kind 1) give the CUPED estimate. In `observational` mode a variant whose randomized
      arms both reach `min_units` keeps it ("randomized data wins"); otherwise its estimate is the IPW
      difference-in-differences over randomized and non-random units with the propensity `p(variant | pre vector,
      pre cluster)` of that comparison, units outside `p ∈ [0.05, 0.95]` trimmed, `se` × 1.5. A comparison whose
      sample lacks an arm, or whose propensity model fails, falls back to the randomized estimate (`errors`);
    * empirical-Bayes shrinkage across the fit's estimates per dim; per cluster (when the policy uses clusters and
      the space has them) the same estimator within the pre-period cluster, shrunk toward the global delta;
    * exploitable when both arms have `min_units` (1000) units, the first exposures span `min_days` (7) days and
      there is an estimate; a cluster needs `min_cluster_units` (200) per arm. Explore-arm units per listed variant
      get an SRM χ² against equal shares; p < 0.001 blocks the model.

  `diagnostics.state`: `blocked` (SRM), `learning` (no exploitable variant: non-explore users get the fallback) or
  `ready`. `biased` is true when any delta came from observational data.
  """
  alias Ket.Behavior.{Definition, Kernels}
  alias Ket.Policies.{Deltas, SQL}

  @defaults [
    min_units: 1000,
    min_cluster_units: 200,
    min_days: 7,
    lookback_days: 56,
    sample: 100_000,
    l2: 1.0,
    inflate: 1.5
  ]
  @srm_alpha 0.001

  @doc "The fit settings (`opts` may override them: tests, the bench)."
  @spec defaults() :: keyword()
  def defaults, do: @defaults

  @doc """
  Fits `definition` (normalized, with `controls` `%{flag => control variant}`) on the space `model`
  (`Ket.Behavior.Model`). `opts`: `today` (Date, UTC) and the `defaults/0` keys.
  """
  @spec run(map(), map(), Ket.Behavior.Model.t(), SQL.ctx(), keyword()) ::
          {:ok, map()} | {:error, Ket.Error.t()}
  def run(definition, controls, model, ctx, opts \\ []) do
    o = Keyword.merge(@defaults, Keyword.take(opts, Keyword.keys(@defaults)))
    today = opts[:today] || Date.utc_today()
    cands = definition["candidates"]
    mode = definition["delta_source"]

    spec = %{
      flags: Enum.map(cands, & &1["flag"]),
      variants: Enum.map(cands, & &1["variants"]),
      sources: if(mode == "observational", do: [1, 2], else: [1]),
      stats: model.stats,
      clusters: definition["use_clusters"] == true,
      today: today,
      lookback_days: o[:lookback_days]
    }

    d = Definition.out_dims(model.stats["definition"])
    k = SQL.clusters_k(spec)

    with {:ok, rows} <- SQL.stats(ctx, spec),
         {:ok, excl} <- SQL.exclusions(ctx, spec) do
      by_g = Enum.group_by(rows, & &1.g)

      comps =
        for {c, g} <- Enum.with_index(cands, 1),
            ctl = controls[c["flag"]],
            x <- c["variants"],
            x != ctl,
            do: comparison(g, c["flag"], x, ctl, Map.get(by_g, g, []), spec.sources, d, k)

      need =
        if mode == "observational",
          do: Enum.filter(comps, &(not rand_ok?(&1, o))),
          else: []

      with {:ok, obs, prop_diag, errors} <- observational(ctx, spec, need, d, k, o) do
        {:ok,
         assemble(%{
           definition: definition,
           controls: controls,
           model: model,
           by_g: by_g,
           excl: excl,
           comps: comps,
           obs: obs,
           propensity: prop_diag,
           errors: errors,
           o: o,
           today: today,
           d: d,
           k: k
         })}
      end
    end
  end

  # ---- comparisons ----

  defp comparison(g, flag, x, ctl, rows, sources, d, k) do
    pick = fn variant, kinds, c ->
      rows
      |> Enum.filter(&(&1.variant == variant and &1.kind in kinds and (c == nil or &1.c == c)))
      |> Deltas.sum(d)
    end

    %{
      g: g,
      flag: flag,
      treated: x,
      control: ctl,
      rand: %{c: pick.(ctl, [1], nil), t: pick.(x, [1], nil)},
      rand_clusters:
        for(j <- 1..k//1, into: %{}, do: {j, {pick.(ctl, [1], j), pick.(x, [1], j)}}),
      all: %{c: pick.(ctl, sources, nil), t: pick.(x, sources, nil)}
    }
  end

  defp rand_ok?(cmp, o), do: cmp.rand.c.n >= o[:min_units] and cmp.rand.t.n >= o[:min_units]

  # ---- the observational estimates: propensity models, then one weighted statement ----

  defp observational(_ctx, _spec, [], _d, _k, _o), do: {:ok, %{}, %{}, []}

  defp observational(ctx, spec, need, d, k, o) do
    gs = need |> Enum.map(& &1.g) |> Enum.uniq()
    per = max(1, div(o[:sample], length(gs)))

    with {:ok, sample} <- SQL.sample(ctx, spec, gs, per) do
      by_g = Enum.group_by(sample, &elem(&1, 0))

      {fitted, diag, errors} =
        Enum.reduce(need, {[], %{}, []}, fn cmp, acc ->
          collect(propensity(Map.get(by_g, cmp.g, []), cmp, d, k, o), cmp, acc)
        end)

      weighted(ctx, spec, fitted, diag, errors, o)
    end
  end

  defp collect({:ok, model}, cmp, {fitted, diag, errors}),
    do: {fitted ++ [Map.merge(cmp, model)], put_in2(diag, cmp, describe(model)), errors}

  defp collect({:error, why}, cmp, {fitted, diag, errors}),
    do:
      {fitted, diag, errors ++ [%{"flag" => cmp.flag, "variant" => cmp.treated, "error" => why}]}

  defp weighted(_ctx, _spec, [], diag, errors, _o), do: {:ok, %{}, diag, errors}

  defp weighted(ctx, spec, fitted, diag, errors, o) do
    with {:ok, rows} <- SQL.ipw(ctx, spec, fitted) do
      by_ci = Enum.group_by(rows, & &1.ci)

      obs =
        fitted
        |> Enum.with_index(1)
        |> Map.new(fn {cmp, ci} ->
          {{cmp.g, cmp.treated}, ipw_estimate(Map.get(by_ci, ci, []), length(cmp.rand.c.sy), o)}
        end)

      {:ok, obs, diag, errors}
    end
  end

  defp ipw_estimate(rows, d, o) do
    arm = fn t, c ->
      rows
      |> Enum.filter(&(&1.t == t and (c == nil or &1.c == c)))
      |> Enum.reduce(empty_ipw(d), &Deltas.add_ipw(&2, &1))
    end

    clusters = rows |> Enum.map(& &1.c) |> Enum.uniq() |> Enum.filter(&(&1 > 0))

    %{
      c: arm.(0, nil),
      t: arm.(1, nil),
      clusters: Map.new(clusters, &{&1, {arm.(0, &1), arm.(1, &1)}}),
      inflate: o[:inflate]
    }
  end

  defp empty_ipw(d) do
    z = List.duplicate(0.0, d)
    %{n: 0, kept: 0, sw: 0.0, sw2: 0.0, swd: z, sw2d: z, sw2dd: z, sy: z}
  end

  # L2 logistic regression of "treated" on [pre vector, one-hot pre cluster] over the comparison's sample rows
  defp propensity(sample, cmp, d, k, o) do
    rows =
      for {_, v, c, x} <- sample, v in [cmp.treated, cmp.control], do: {v == cmp.treated, c, x}

    {nt, nc} = {Enum.count(rows, &elem(&1, 0)), Enum.count(rows, &(not elem(&1, 0)))}

    if nt < 2 or nc < 2 do
      {:error, "the propensity sample has #{nt} treated and #{nc} control units (needs 2 each)"}
    else
      x = IO.iodata_to_binary(for {_, c, v} <- rows, do: Kernels.pack(v ++ onehot(c, k)))
      y = Kernels.pack(for {t, _, _} <- rows, do: label(t))
      logistic(Kernels.logistic(x, d + k, y, l2: o[:l2]), d + k, length(rows), nt)
    end
  end

  defp logistic({:ok, m}, dims, sample, nt) do
    w = Kernels.unpack(m.weights)

    {:ok,
     %{
       weights: Enum.take(w, dims),
       intercept: List.last(w),
       converged: m.converged,
       iterations: m.iterations,
       sample: sample,
       sample_treated: nt
     }}
  end

  defp logistic({:error, e}, _dims, _sample, _nt), do: {:error, "propensity model: #{e.message}"}

  defp label(true), do: 1.0
  defp label(false), do: 0.0

  defp onehot(_c, 0), do: []
  defp onehot(c, k), do: for(j <- 1..k, do: if(c == j, do: 1.0, else: 0.0))

  defp describe(m),
    do: %{
      "weights" => m.weights,
      "intercept" => m.intercept,
      "converged" => m.converged,
      "iterations" => m.iterations,
      "sample" => m.sample,
      "sample_treated" => m.sample_treated
    }

  defp put_in2(map, cmp, v),
    do: Map.update(map, cmp.flag, %{cmp.treated => v}, &Map.put(&1, cmp.treated, v))

  # ---- the model ----

  defp assemble(st) do
    %{definition: definition, controls: controls, model: model, by_g: by_g, o: o, d: d, k: k} = st
    cands = definition["candidates"]
    ests = Enum.map(st.comps, &estimate(&1, st.obs[{&1.g, &1.treated}]))
    tau2 = ests |> Enum.map(& &1.raw) |> Enum.reject(&is_nil/1) |> Deltas.tau2(d)
    ests = Enum.map(ests, &finish(&1, tau2, o))

    srm =
      for {c, g} <- Enum.with_index(cands, 1), into: %{} do
        rows = Map.get(by_g, g, [])
        counts = for v <- c["variants"], do: explore_units(rows, v)
        p = Deltas.srm(counts)

        {c["flag"],
         %{"p" => p, "ok" => p >= @srm_alpha, "units" => Map.new(Enum.zip(c["variants"], counts))}}
      end

    state =
      cond do
        Enum.any?(srm, fn {_, s} -> not s["ok"] end) -> "blocked"
        Enum.any?(ests, & &1.exploitable) -> "ready"
        true -> "learning"
      end

    deltas =
      Enum.reduce(ests, %{}, fn e, acc ->
        Map.update(acc, e.flag, %{e.variant => render(e)}, &Map.put(&1, e.variant, render(e)))
      end)

    w = SQL.windows(st.today, o[:lookback_days])

    diagnostics = %{
      "state" => state,
      "controls" => controls,
      "window" => %{
        "t0_from" => Date.to_iso8601(w.t0_from),
        "t0_to" => Date.to_iso8601(w.t0_to),
        "pre_days" => w.pre_days,
        "burn_in_days" => w.burn_in_days,
        "post_days" => w.post_days
      },
      "space" => %{
        "model_version" => model.model_version,
        "dims" => model.stats["dim_names"] || [],
        "clusters" => k,
        "cluster_sizes" => cluster_sizes(model.stats)
      },
      "thresholds" => %{
        "min_units" => o[:min_units],
        "min_cluster_units" => o[:min_cluster_units],
        "min_days" => o[:min_days]
      },
      "srm" => srm,
      "excluded" =>
        for {c, g} <- Enum.with_index(cands, 1), into: %{} do
          e =
            Map.get(st.excl, g, %{
              multi_exposed: 0,
              policy_served: 0,
              non_random: 0,
              unlisted_variant: 0
            })

          {c["flag"], Map.new(e, fn {key, v} -> {to_string(key), v} end)}
        end,
      "overlap" => overlap(ests),
      "propensity" => st.propensity,
      "learning" => learning(ests, o),
      "shrinkage" => %{"tau2" => tau2},
      "heterogeneity" => heterogeneity(ests),
      "errors" => st.errors
    }

    %{
      delta_source: String.to_existing_atom(definition["delta_source"]),
      biased: Enum.any?(ests, &(&1.source == "observational" and &1.raw != nil)),
      space_model_version: model.model_version,
      deltas: deltas,
      scorers: [],
      diagnostics: diagnostics
    }
  end

  defp cluster_sizes(%{"clusters" => %{"sizes" => sizes}}), do: sizes
  defp cluster_sizes(_stats), do: nil

  # Cochran's Q across a variant's per-cluster raw estimates (#154)
  defp heterogeneity(ests) do
    for e <- ests,
        h = Deltas.heterogeneity(for({_, c} <- Enum.sort(e.clusters), c.raw, do: c.raw)),
        reduce: %{} do
      acc -> Map.update(acc, e.flag, %{e.variant => h}, &Map.put(&1, e.variant, h))
    end
  end

  defp explore_units(rows, v),
    do: rows |> Enum.filter(&(&1.variant == v)) |> Enum.map(& &1.ne) |> Enum.sum()

  # the raw global estimate and its per-cluster ones, randomized or observational
  defp estimate(cmp, nil) do
    %{
      flag: cmp.flag,
      variant: cmp.treated,
      source: "randomized",
      raw: cuped_raw(cmp.rand.c, cmp.rand.t),
      theta: theta(cmp.rand.c, cmp.rand.t),
      naive: nil,
      n: cmp.rand.t.n,
      n_control: cmp.rand.c.n,
      days: Deltas.days([cmp.rand.c, cmp.rand.t]),
      overlap: nil,
      clusters:
        Map.new(cmp.rand_clusters, fn {j, {c, t}} ->
          {j, %{raw: cuped_raw(c, t), n: t.n, n_control: c.n}}
        end)
    }
  end

  defp estimate(cmp, ipw) do
    %{
      flag: cmp.flag,
      variant: cmp.treated,
      source: "observational",
      raw: Deltas.ipw(ipw.c, ipw.t, ipw.inflate),
      theta: nil,
      naive: Deltas.naive(ipw.c, ipw.t),
      n: ipw.t.kept,
      n_control: ipw.c.kept,
      days: Deltas.days([cmp.all.c, cmp.all.t]),
      overlap: %{"units" => ipw.c.n + ipw.t.n, "kept" => ipw.c.kept + ipw.t.kept},
      clusters:
        Map.new(ipw.clusters, fn {j, {c, t}} ->
          {j, %{raw: Deltas.ipw(c, t, ipw.inflate), n: t.kept, n_control: c.kept}}
        end)
    }
  end

  defp cuped_raw(c, t) do
    case Deltas.cuped(c, t) do
      nil -> nil
      e -> Map.take(e, [:delta, :se])
    end
  end

  defp theta(c, t) do
    case Deltas.cuped(c, t) do
      nil -> nil
      e -> e.theta
    end
  end

  defp finish(e, tau2, o) do
    shrunk = e.raw && Deltas.shrink(e.raw, tau2)

    exploitable =
      e.raw != nil and min(e.n, e.n_control) >= o[:min_units] and e.days >= o[:min_days]

    clusters =
      Map.new(e.clusters, fn {j, c} ->
        {delta, w} =
          case {c.raw, shrunk} do
            {nil, _} -> {nil, 0.0}
            {_, nil} -> {nil, 0.0}
            {raw, s} -> Deltas.toward(raw.delta, s.delta, min(c.n, c.n_control))
          end

        ok = exploitable and delta != nil and min(c.n, c.n_control) >= o[:min_cluster_units]
        {j, Map.merge(c, %{delta: delta, w: w, exploitable: ok})}
      end)

    Map.merge(e, %{shrunk: shrunk, exploitable: exploitable, clusters: clusters})
  end

  defp render(e) do
    shrunk = e.shrunk || %{delta: nil, factor: nil}
    raw = e.raw || %{delta: nil, se: nil}

    %{
      "n" => e.n,
      "n_control" => e.n_control,
      "source" => e.source,
      "days" => e.days,
      "exploitable" => e.exploitable,
      "delta" => shrunk.delta,
      "shrink" => shrunk.factor,
      "raw" => raw.delta,
      "se" => raw.se,
      "theta" => e.theta,
      "naive" => e.naive,
      "clusters" => if(e.clusters != %{}, do: Map.new(e.clusters, &render_cluster/1))
    }
    |> Map.reject(fn {k, v} -> k in ["theta", "naive", "clusters"] and is_nil(v) end)
  end

  defp render_cluster({j, c}) do
    raw = c.raw || %{delta: nil, se: nil}

    {Integer.to_string(j),
     %{
       "n" => c.n,
       "n_control" => c.n_control,
       "delta" => c.delta,
       "raw" => raw.delta,
       "se" => raw.se,
       "w" => c.w,
       "exploitable" => c.exploitable
     }}
  end

  defp overlap(ests) do
    for e <- ests, e.overlap, reduce: %{} do
      acc ->
        v = Map.put(e.overlap, "trimmed", e.overlap["units"] - e.overlap["kept"])
        Map.update(acc, e.flag, %{e.variant => v}, &Map.put(&1, e.variant, v))
    end
  end

  defp eta(needed, rate) when needed > 0 and rate > 0, do: ceil(needed / rate)
  defp eta(_needed, _rate), do: nil

  defp learning(ests, o) do
    for e <- ests, reduce: %{} do
      acc ->
        have = min(e.n, e.n_control)
        needed = max(o[:min_units] - have, 0)

        reasons =
          for {true, r} <- [
                {e.raw == nil, "no_estimate"},
                {needed > 0, "min_units"},
                {e.days < o[:min_days], "min_days"}
              ],
              do: r

        rate = if e.days > 0, do: have / e.days, else: 0

        v = %{
          "state" => if(e.exploitable, do: "exploitable", else: "learning"),
          "reasons" => reasons,
          "n" => e.n,
          "n_control" => e.n_control,
          "days" => e.days,
          "needed" => needed,
          "eta_days" => eta(needed, rate),
          "mde" => e.raw && Deltas.mde(e.raw.se)
        }

        Map.update(acc, e.flag, %{e.variant => v}, &Map.put(&1, e.variant, v))
    end
  end
end
