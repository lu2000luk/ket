defmodule Ket.Policies.Scorers do
  @moduledoc """
  The scoring of a fitted policy (05 §8.6.2; pure Elixir, no I/O), global or per behavior cluster (#154).

  `build/3` turns a model's deltas (`Ket.Policies.Fit`) and the definition's weighted targets into per-dimension
  terms: `w_k` (`dim_weights`), `a_k = Σ_j α_j m_jk` and `b_k = Σ_j α_j m_jk t_jk`. For `sq_euclidean`,
  `S(a; v) = Σ_k w_k (a_k (v_k + Δ_ak)² − 2 b_k (v_k + Δ_ak)) + const + λ_a`, so the gain over control is linear in v:

    * `linear/1`: one scorer per (cluster, flag, variant): `G(v) = −β·v − c`, `β_k = 2 w_k a_k Δ_k`,
      `c = Σ_k w_k (a_k Δ_k² − 2 b_k Δ_k) + λ` (cluster 0 = the global deltas) — the form a batch statement scores;
    * `decide/4`: one user's assignment: greedy over flags (take the best single variant change, add the next
      while `G` still grows), each step served only when `G > min_margin_z · σ`, `σ² = Σ_k (∂G/∂Δ_k)² se_k²` with
      the chosen variants' `se²` summed. `cosine` scores the targets' weighted cosine similarity directly (no linear
      form) with its analytic gradient for σ.

  Per cluster: a user in cluster `c` uses a variant's cluster delta (already shrunk toward the global one by the fit,
  `w_c = n_c / (n_c + 500)`) when that cluster estimate is exploitable, with `se = √(w_c² se_c² + (1 − w_c)² se_g²)`;
  otherwise the global shrunk delta and its se. Only globally exploitable variants are ever chosen. `clusters:
  false` (or `use_clusters: false`, or a model without clusters) scores everyone with the global deltas.

  Targets: `manual` targets carry their dims; the other kinds (`conditioned`, `cohort`, `script`) are resolved by
  the caller and passed as `targets: %{key => %{dim => value}}` (#152 resolves them at assignment time).
  """
  alias Ket.Error

  @type built :: %{
          dims: [String.t()],
          distance: String.t(),
          w: [float()],
          a: [float()],
          b: [float()],
          targets: [%{weight: float(), mask: [float()], t: [float()]}],
          z: float(),
          clusters: boolean(),
          flags: [map()]
        }

  @doc """
  Builds the scoring terms of `model` (a `Ket.Policies.Model` or the fit map: `deltas`, `diagnostics`) for the
  normalized `definition`. `opts`: `targets` (`%{key => %{dim => value}}` for non-manual targets).
  """
  @spec build(map(), map(), keyword()) :: {:ok, built()} | {:error, Error.t()}
  def build(model, definition, opts \\ []) do
    diag = model.diagnostics || %{}
    dims = get_in(diag, ["space", "dims"]) || []
    index = dims |> Enum.with_index() |> Map.new()
    resolved = opts[:targets] || %{}

    with :ok <- inline(model.deltas),
         {:ok, targets} <- targets(definition["targets"], resolved, index, length(dims)),
         {:ok, w} <- dim_weights(definition["dim_weights"] || %{}, index, length(dims)) do
      a = sum_targets(targets, length(dims), fn t, k -> t.weight * Enum.at(t.mask, k) end)

      b =
        sum_targets(targets, length(dims), fn t, k ->
          t.weight * Enum.at(t.mask, k) * Enum.at(t.t, k)
        end)

      {:ok,
       %{
         dims: dims,
         distance: definition["distance"] || "sq_euclidean",
         w: w,
         a: a,
         b: b,
         targets: targets,
         z: (definition["min_margin_z"] || 1.0) * 1.0,
         clusters: definition["use_clusters"] != false and clustered?(diag),
         flags: flags(definition["candidates"], diag["controls"] || %{}, model.deltas)
       }}
    end
  end

  defp clustered?(diag), do: (get_in(diag, ["space", "clusters"]) || 0) > 0

  defp inline(%{"$storage" => _}),
    do: {:error, Error.new(:invalid_input, "the model's deltas are in object storage; load them")}

  defp inline(_), do: :ok

  defp targets(list, resolved, index, d) do
    Enum.reduce_while(list || [], {:ok, []}, fn t, {:ok, acc} ->
      dims = if t["kind"] == "manual", do: t["dims"], else: resolved[t["key"]]

      case dense(dims, index, d) do
        {:ok, {mask, vals}} ->
          {:cont, {:ok, acc ++ [%{weight: t["weight"] * 1.0, mask: mask, t: vals}]}}

        {:error, why} ->
          {:halt,
           {:error, Error.new(:invalid_input, "target #{t["key"]}: #{why}", %{target: t["key"]})}}
      end
    end)
  end

  defp dense(nil, _index, _d), do: {:error, "not resolved (pass its dims in targets)"}

  defp dense(dims, index, d) when is_map(dims) do
    case Enum.reject(Map.keys(dims), &Map.has_key?(index, &1)) do
      [] ->
        by_k = Map.new(dims, fn {name, v} -> {index[name], v * 1.0} end)

        {:ok,
         {for(k <- 0..(d - 1)//1, do: if(Map.has_key?(by_k, k), do: 1.0, else: 0.0)),
          for(k <- 0..(d - 1)//1, do: Map.get(by_k, k, 0.0))}}

      unknown ->
        {:error, "dims not in the space's model: #{Enum.join(unknown, ", ")}"}
    end
  end

  defp dense(_dims, _index, _d), do: {:error, "dims must be an object"}

  defp dim_weights(weights, index, d) do
    case Enum.reject(Map.keys(weights), &Map.has_key?(index, &1)) do
      [] ->
        by_k = Map.new(weights, fn {name, v} -> {index[name], v * 1.0} end)
        {:ok, for(k <- 0..(d - 1)//1, do: Map.get(by_k, k, 1.0))}

      unknown ->
        {:error,
         Error.new(
           :invalid_input,
           "dim_weights: dims not in the space's model: #{Enum.join(unknown, ", ")}"
         )}
    end
  end

  defp sum_targets(targets, d, f),
    do: for(k <- 0..(d - 1)//1, do: Enum.sum(for(t <- targets, do: f.(t, k))) * 1.0)

  defp flags(candidates, controls, deltas) do
    for c <- candidates || [] do
      flag = c["flag"]
      control = c["control"] || controls[flag]
      cost = c["cost"] || %{}

      options =
        for x <- c["variants"],
            x != control,
            e = get_in(deltas, [flag, x]),
            is_map(e) and e["exploitable"] == true and is_list(e["delta"]) and is_list(e["se"]),
            do: %{
              variant: x,
              cost: Map.get(cost, x, 0) * 1.0,
              global: %{delta: e["delta"], se2: Enum.map(e["se"], &(&1 * &1))},
              clusters: cluster_options(e)
            }

      %{flag: flag, control: control, options: options}
    end
  end

  defp cluster_options(%{"clusters" => cs, "se" => se_g}) when is_map(cs) do
    for {j, c} <- cs,
        c["exploitable"] == true and is_list(c["delta"]) and is_list(c["se"]),
        into: %{} do
      w = c["w"] * 1.0

      {to_int(j),
       %{
         delta: c["delta"],
         se2: Enum.zip_with(c["se"], se_g, &(w * w * &1 * &1 + (1 - w) * (1 - w) * &2 * &2))
       }}
    end
  end

  defp cluster_options(_e), do: %{}

  defp to_int(j) when is_integer(j), do: j
  defp to_int(j), do: String.to_integer(j)

  # the option's delta for a user in `cluster`: the cluster's when exploitable, else the global one
  defp pick(opt, cluster, true) do
    case opt.clusters[cluster] do
      nil -> {opt.global, "global"}
      c -> {c, "cluster"}
    end
  end

  defp pick(opt, _cluster, false), do: {opt.global, "global"}

  # ---- linear scorers ----

  @doc """
  The linear scorers (sq_euclidean only): `%{cluster, flag, variant, beta, c}` per exploitable variant, cluster 0
  = the global deltas, then one per cluster that has an exploitable cluster delta.
  """
  @spec linear(built()) :: {:ok, [map()]} | {:error, Error.t()}
  def linear(%{distance: "cosine"}),
    do:
      {:error, Error.new(:invalid_input, "cosine policies have no linear scorers; use decide/4")}

  def linear(b) do
    {:ok,
     for f <- b.flags,
         opt <- f.options,
         {j, est} <- [{0, opt.global} | if(b.clusters, do: Enum.sort(opt.clusters), else: [])] do
       beta = for {w, a, dk} <- zip3(b.w, b.a, est.delta), do: 2 * w * a * dk

       c =
         Enum.sum(
           for {{w, a, bk}, dk} <- Enum.zip(zip3(b.w, b.a, b.b), est.delta),
               do: w * (a * dk * dk - 2 * bk * dk)
         ) + opt.cost

       %{cluster: j, flag: f.flag, variant: opt.variant, beta: beta, c: c}
     end}
  end

  defp zip3(a, b, c), do: Enum.zip([a, b, c])

  # ---- one user ----

  @doc """
  One user's assignment from vector `v` (the space's dims) in `cluster` (0 = none): `%{assignment: %{flag =>
  variant}, margin, sigma, sources: %{flag => "cluster" | "global"}, changed: [flag]}`; every candidate flag is
  in `assignment`, unchanged flags at their control. `opts`: `clusters: false` uses the global deltas only.
  """
  @spec decide(built(), [number()], non_neg_integer(), keyword()) :: map()
  def decide(b, v, cluster, opts \\ []) do
    use? = b.clusters and Keyword.get(opts, :clusters, true) and cluster > 0
    d = length(b.dims)
    zero = List.duplicate(0.0, d)
    start = %{delta: zero, se2: zero, cost: 0.0, g: 0.0, sigma: 0.0, picked: %{}, sources: %{}}
    st = greedy(b, v, cluster, use?, start)

    %{
      assignment: Map.new(b.flags, &{&1.flag, Map.get(st.picked, &1.flag, &1.control)}),
      margin: st.g,
      sigma: st.sigma,
      sources: st.sources,
      changed: b.flags |> Enum.map(& &1.flag) |> Enum.filter(&Map.has_key?(st.picked, &1))
    }
  end

  defp greedy(b, v, cluster, use?, st) do
    steps =
      for f <- b.flags,
          not Map.has_key?(st.picked, f.flag),
          opt <- f.options do
        {est, source} = pick(opt, cluster, use?)
        delta = Enum.zip_with(st.delta, est.delta, &(&1 + &2))
        se2 = Enum.zip_with(st.se2, est.se2, &(&1 + &2))
        cost = st.cost + opt.cost
        {g, sigma} = gain(b, v, delta, se2, cost)
        {f.flag, opt.variant, source, delta, se2, cost, g, sigma}
      end

    case steps
         |> Enum.filter(fn {_, _, _, _, _, _, g, sigma} -> g > st.g and g > b.z * sigma end)
         |> Enum.max_by(&elem(&1, 6), fn -> nil end) do
      nil ->
        st

      {flag, x, source, delta, se2, cost, g, sigma} ->
        greedy(b, v, cluster, use?, %{
          st
          | delta: delta,
            se2: se2,
            cost: cost,
            g: g,
            sigma: sigma,
            picked: Map.put(st.picked, flag, x),
            sources: Map.put(st.sources, flag, source)
        })
    end
  end

  @doc "`{G, σ}` of a combined delta (`se2` summed) and cost for vector `v`: the gain over control and its se."
  @spec gain(built(), [number()], [float()], [float()], float()) :: {float(), float()}
  def gain(%{distance: "cosine"} = b, v, delta, se2, cost) do
    u = Enum.zip_with(v, delta, &(&1 + &2))

    {s0, _} = cosine(b, v)
    {s1, grad} = cosine(b, u)
    # S = Σ α (1 − cos): G = S(v) − S(v + Δ) − λ; ∂G/∂Δ = Σ α ∂cos/∂u
    {s0 - s1 - cost, sigma(grad, se2)}
  end

  def gain(b, v, delta, se2, cost) do
    rows = Enum.zip([b.w, b.a, b.b, v, delta])

    g =
      -Enum.sum(
        for {w, a, bk, vk, dk} <- rows, do: w * (a * (2 * vk * dk + dk * dk) - 2 * bk * dk)
      ) -
        cost

    grad = for {w, a, bk, vk, dk} <- rows, do: -2 * w * (a * (vk + dk) - bk)
    {g, sigma(grad, se2)}
  end

  defp sigma(grad, se2),
    do: :math.sqrt(Enum.sum(Enum.zip_with(grad, se2, &(&1 * &1 * &2))))

  # S = Σ_j α_j (1 − cos_j(u)) over each target's dims (weighted by w), and −∂S/∂u
  defp cosine(b, u) do
    d = length(u)

    Enum.reduce(b.targets, {0.0, List.duplicate(0.0, d)}, fn t, {s, grad} ->
      {st, g} = cosine_term(t, Enum.zip([b.w, t.mask, t.t, u]))
      {s + st, if(g, do: Enum.zip_with(grad, g, &(&1 + &2)), else: grad)}
    end)
  end

  # one target: {α (1 − cos), α ∂cos/∂u or nil when either side is zero}
  defp cosine_term(t, rows) do
    ut = Enum.sum(for {w, m, tk, uk} <- rows, do: w * m * tk * uk)
    uu = Enum.sum(for {w, m, _, uk} <- rows, do: w * m * uk * uk)
    tt = Enum.sum(for {w, m, tk, _} <- rows, do: w * m * tk * tk)

    if uu == 0 or tt == 0 do
      {t.weight, nil}
    else
      nu = :math.sqrt(uu)
      nt = :math.sqrt(tt)
      cos = ut / (nu * nt)

      {t.weight * (1 - cos),
       for(
         {w, m, tk, uk} <- rows,
         do: t.weight * (w * m * tk / (nu * nt) - cos * w * m * uk / uu)
       )}
    end
  end

  @doc """
  The weighted target distance `S(v)` without costs (the quantity a policy lowers): sq_euclidean over each target's
  dims, or `Σ α (1 − cos)`. Evaluation and tests compare assignments with it.
  """
  @spec distance(built(), [number()]) :: float()
  def distance(%{distance: "cosine"} = b, v), do: elem(cosine(b, v), 0)

  def distance(b, v) do
    Enum.sum(
      for t <- b.targets,
          {w, m, tk, vk} <- Enum.zip([b.w, t.mask, t.t, v]),
          do: t.weight * w * m * (vk - tk) * (vk - tk)
    )
  end
end
