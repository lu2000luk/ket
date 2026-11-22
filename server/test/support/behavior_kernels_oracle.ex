defmodule Ket.Behavior.KernelsOracle do
  @moduledoc false
  # Pure-Elixir oracle for Ket.Behavior.Kernels (01 §11.4: the Elixir version stays in test/support as the
  # differential-test oracle). It mirrors native/ket_native operation for operation on lists of rows: f64 sums in row
  # order, f32 rounding wherever the NIF hands back f32, the same :rand draws.
  alias Ket.Behavior.Kernels

  def f32(v) do
    <<r::float-32-little>> = <<v::float-32-little>>
    r
  end

  def rows(bin, d), do: bin |> Kernels.unpack() |> Enum.chunk_every(d)

  defp dot(a, b), do: Enum.zip_reduce(a, b, 0.0, fn x, y, s -> s + x * y end)

  defp sq_dist(a, b),
    do:
      Enum.zip_reduce(a, b, 0.0, fn x, y, s ->
        t = x - y
        s + t * t
      end)

  def affine(xs, ws, b \\ [], center \\ []) do
    b = if b == [], do: List.duplicate(0.0, length(ws)), else: b
    Enum.map(xs, &affine_row(centered(&1, center), ws, b))
  end

  defp centered(x, []), do: x
  defp centered(x, center), do: Enum.zip_with(x, center, &(&1 - &2))

  defp affine_row(r, ws, b),
    do:
      Enum.zip_with(ws, b, fn w, s0 ->
        f32(Enum.zip_reduce(r, w, s0, fn a, c, s -> s + a * c end))
      end)

  def nearest(xs, cs) do
    xs
    |> Enum.map(&nearest_of(&1, cs))
    |> Enum.map(fn {j, s} -> {j, f32(s)} end)
    |> Enum.unzip()
  end

  defp nearest_of(x, cs) do
    cs
    |> Enum.with_index()
    |> Enum.reduce(nil, fn {c, j}, best ->
      s = sq_dist(x, c)

      case best do
        {_, bs} when bs <= s -> best
        _ -> {j, s}
      end
    end)
  end

  def kmeanspp(xs, k, seed) do
    n = length(xs)
    rng = :rand.seed_s(:exsss, seed)
    {u, rng} = :rand.uniform_real_s(rng)
    c0 = Enum.at(xs, min(trunc(u * n), n - 1))
    seed_rest(xs, n, k - 1, [c0], Enum.map(xs, &f32(sq_dist(&1, c0))), rng)
  end

  defp seed_rest(_xs, _n, 0, cs, _dist, _rng), do: Enum.reverse(cs)

  defp seed_rest(xs, n, left, cs, dist, rng) do
    {u, rng} = :rand.uniform_real_s(rng)
    total = Enum.reduce(dist, 0.0, &(&2 + &1))
    i = if total <= 0, do: min(trunc(u * n), n - 1), else: pick(dist, u * total)
    c = Enum.at(xs, i)

    dist =
      Enum.zip_with(xs, dist, fn x, p ->
        s = f32(sq_dist(x, c))
        if p <= s, do: p, else: s
      end)

    seed_rest(xs, n, left - 1, [c | cs], dist, rng)
  end

  # first positive weight whose running sum passes target, else the last positive one
  def pick(w, target) do
    w
    |> Enum.with_index()
    |> Enum.reduce_while({0.0, nil}, fn {v, i}, {cum, last} ->
      cond do
        v <= 0 -> {:cont, {cum, last}}
        cum + v > target -> {:halt, {:found, i}}
        true -> {:cont, {cum + v, i}}
      end
    end)
    |> case do
      {:found, i} -> i
      {_cum, last} -> last
    end
  end

  def kmeans(xs, k, opts \\ []) do
    cs = opts[:init] || kmeanspp(xs, k, Keyword.get(opts, :seed, 0))
    lloyd(xs, cs, 1, Keyword.get(opts, :max_iter, 20), Keyword.get(opts, :tol, 1.0e-6))
  end

  defp lloyd(xs, cs, it, max_iter, tol) do
    k = length(cs)
    d = length(hd(cs))
    zero = {0.0, Tuple.duplicate(0.0, k), Tuple.duplicate(List.duplicate(0.0, d), k)}

    {inertia, counts, sums} =
      Enum.reduce(xs, zero, fn x, {ine, counts, sums} ->
        {j, s} = nearest_of(x, cs)

        {ine + s, put_elem(counts, j, elem(counts, j) + 1.0),
         put_elem(sums, j, Enum.zip_with(elem(sums, j), x, &(&1 + &2)))}
      end)

    {new, shift, empty} =
      cs
      |> Enum.with_index()
      |> Enum.reduce({[], 0.0, 0}, fn {old, j}, {acc, shift, empty} ->
        count = elem(counts, j)

        if count > 0 do
          new = Enum.map(elem(sums, j), &f32(&1 / count))
          {[new | acc], max(shift, sq_dist(new, old)), empty}
        else
          {[old | acc], shift, empty + 1}
        end
      end)

    new = Enum.reverse(new)

    if shift <= tol or it >= max_iter,
      do: %{
        centroids: new,
        inertia: inertia,
        iterations: it,
        converged: shift <= tol,
        empty: empty
      },
      else: lloyd(xs, new, it + 1, max_iter, tol)
  end

  def moments(xs) do
    n = length(xs)
    d = length(hd(xs))

    mean =
      xs
      |> Enum.reduce(List.duplicate(0.0, d), &Enum.zip_with(&1, &2, fn a, b -> a + b end))
      |> Enum.map(&(&1 / n))

    devs = Enum.map(xs, &Enum.zip_with(&1, mean, fn a, m -> a - m end))

    cov = for i <- 0..(d - 1), do: for(j <- 0..(d - 1), do: co_moment(devs, i, j, n))

    %{count: n, mean: Enum.map(mean, &f32/1), covariance: cov}
  end

  defp co_moment(devs, i, j, n),
    do: f32(Enum.reduce(devs, 0.0, fn r, s -> s + Enum.at(r, i) * Enum.at(r, j) end) / (n - 1))

  def pca(xs, dims, opts \\ []) do
    m = moments(xs)
    Map.merge(pca_covariance(m.covariance, dims, opts), %{mean: m.mean, count: m.count})
  end

  def pca_covariance(cov, dims, opts \\ []) do
    d = length(cov)
    rng = :rand.seed_s(:exsss, Keyword.get(opts, :seed, 0))
    max_iter = Keyword.get(opts, :max_iter, 300)
    tol = Keyword.get(opts, :tol, 1.0e-9)

    {comps, vals, conv, _rng} =
      Enum.reduce(1..dims, {[], [], [], rng}, fn _, {comps, vals, conv, rng} ->
        {v0, rng} =
          Enum.map_reduce(1..d, rng, fn _, rng ->
            {u, rng} = :rand.uniform_real_s(rng)
            {f32(2 * u - 1), rng}
          end)

        {v, lambda, c} = power(cov, comps, vals, v0, max_iter, tol)
        {comps ++ [v], vals ++ [f32(max(lambda, 0.0))], conv ++ [c], rng}
      end)

    total =
      cov |> Enum.with_index() |> Enum.reduce(0.0, fn {r, i}, acc -> acc + Enum.at(r, i) end)

    %{
      components: comps,
      eigenvalues: vals,
      explained: Enum.map(vals, &f32(if total > 0, do: &1 / total, else: 0.0)),
      total_variance: total,
      converged: conv
    }
  end

  defp deflated(cov, prev, vals, v) do
    y = Enum.map(cov, &dot(&1, v))

    prev
    |> Enum.zip(vals)
    |> Enum.reduce(y, fn {u, lam}, y ->
      f = lam * dot(u, v)
      Enum.zip_with(y, u, fn t, a -> t - f * a end)
    end)
  end

  # Gram-Schmidt against the found components, two passes
  defp ortho(y, prev), do: Enum.reduce(prev ++ prev, y, &ortho1/2)

  defp ortho1(u, y) do
    uu = dot(u, u)
    p = if uu > 0, do: dot(u, y) / uu, else: 0.0
    Enum.zip_with(y, u, &(&1 - p * &2))
  end

  defp unit(v) do
    n = :math.sqrt(dot(v, v))
    Enum.map(v, &(&1 / n))
  end

  defp power(cov, prev, vals, v0, iters, tol) do
    v0 = v0 |> unit() |> ortho(prev) |> unit()
    tiny = 1.0e-5 * abs(List.first(vals, 0.0))
    {v, converged, zero} = power_loop(cov, prev, vals, v0, iters, {tol, tiny})
    lambda = if zero, do: 0.0, else: dot(v, deflated(cov, prev, vals, v))

    {_big, sign} =
      Enum.reduce(v, {0.0, 1.0}, fn x, {big, sign} ->
        if abs(x) > big, do: {abs(x), if(x < 0, do: -1.0, else: 1.0)}, else: {big, sign}
      end)

    {Enum.map(v, &f32(&1 * sign)), lambda, converged}
  end

  defp power_loop(_cov, _prev, _vals, v, 0, _tol), do: {v, false, false}

  defp power_loop(cov, prev, vals, v, left, {tol, tiny} = tols) do
    y = cov |> deflated(prev, vals, v) |> ortho(prev)
    norm = :math.sqrt(dot(y, y))

    if norm <= tiny do
      {v, true, true}
    else
      y = Enum.map(y, &(&1 / norm))
      c = abs(dot(y, v))

      if 1.0 - c <= tol,
        do: {y, true, false},
        else: power_loop(cov, prev, vals, y, left - 1, tols)
    end
  end

  def logistic(xs, ys, opts \\ []) do
    d = length(hd(xs))
    l2 = Keyword.get(opts, :l2, 1.0) * 1.0
    newton(xs, ys, List.duplicate(0.0, d + 1), l2, 1, opts)
  end

  defp logit(x, w), do: Enum.zip_reduce(x, w, 0.0, fn a, b, s -> s + a * b end) + List.last(w)

  def sigmoid(z) when z >= 0, do: 1.0 / (1.0 + :math.exp(-z))

  def sigmoid(z) do
    e = :math.exp(z)
    e / (1.0 + e)
  end

  defp newton(xs, ys, w, l2, it, opts) do
    p = length(w)
    d = p - 1
    zero = {0.0, List.duplicate(0.0, p), %{}}

    {loss, g, h} =
      xs
      |> Enum.zip(ys)
      |> Enum.reduce(zero, fn {x, y}, {loss, g, h} ->
        z = logit(x, w)
        pr = sigmoid(z)
        xt = x ++ [1.0]
        r = pr - y
        s = pr * (1.0 - pr)
        loss = loss + (max(z, 0.0) + :math.log(1.0 + :math.exp(-abs(z))) - y * z)
        g = Enum.zip_with(g, xt, fn gi, xi -> gi + r * xi end)

        h =
          for i <- 0..(p - 1), j <- i..(p - 1), reduce: h do
            h ->
              Map.update(
                h,
                {i, j},
                s * Enum.at(xt, i) * Enum.at(xt, j),
                &(&1 + s * Enum.at(xt, i) * Enum.at(xt, j))
              )
          end

        {loss, g, h}
      end)

    hm =
      for i <- 0..(p - 1),
          j <- 0..(p - 1),
          into: %{},
          do: {{i, j}, Map.get(h, {min(i, j), max(i, j)}, 0.0)}

    wd = Enum.take(w, d)
    g = Enum.with_index(g, fn gi, k -> if k < d, do: gi + l2 * Enum.at(w, k), else: gi end)
    hm = Enum.reduce(0..(d - 1)//1, hm, fn k, hm -> Map.update!(hm, {k, k}, &(&1 + l2)) end)
    penalty = Enum.reduce(wd, 0.0, fn wk, acc -> acc + wk * wk end)
    trace = Enum.reduce(0..(p - 1), 0.0, fn i, acc -> acc + hm[{i, i}] end)
    jitter = 1.0e-10 * trace / p + 1.0e-12
    hm = Enum.reduce(0..(p - 1), hm, fn i, hm -> Map.update!(hm, {i, i}, &(&1 + jitter)) end)
    delta = cholesky_solve(hm, g, p)
    w2 = Enum.zip_with(w, delta, fn a, b -> f32(a - b) end)
    step = :math.sqrt(dot(delta, delta))
    objective = loss + 0.5 * l2 * penalty
    tol = Keyword.get(opts, :tol, 1.0e-5)

    if step <= tol or it >= Keyword.get(opts, :max_iter, 25),
      do: %{
        weights: w2,
        intercept: List.last(w2),
        iterations: it,
        converged: step <= tol,
        objective: objective
      },
      else: newton(xs, ys, w2, l2, it + 1, opts)
  end

  defp cholesky_solve(h, g, p) do
    l =
      for i <- 0..(p - 1), j <- 0..i, reduce: %{} do
        l -> cholesky_entry(h, l, i, j)
      end

    z =
      Enum.reduce(0..(p - 1), %{}, fn i, z ->
        s = Enum.reduce(0..(i - 1)//1, Enum.at(g, i), fn k, s -> s - l[{i, k}] * z[k] end)
        Map.put(z, i, s / l[{i, i}])
      end)

    x =
      Enum.reduce((p - 1)..0//-1, %{}, fn i, x ->
        s = Enum.reduce((i + 1)..(p - 1)//1, z[i], fn k, s -> s - l[{k, i}] * x[k] end)
        Map.put(x, i, s / l[{i, i}])
      end)

    for i <- 0..(p - 1), do: x[i]
  end

  defp cholesky_entry(h, l, i, j) do
    s = Enum.reduce(0..(j - 1)//1, h[{i, j}], fn k, s -> s - l[{i, k}] * l[{j, k}] end)
    if i == j, do: Map.put(l, {i, i}, :math.sqrt(s)), else: Map.put(l, {i, j}, s / l[{j, j}])
  end

  def predict(xs, w), do: Enum.map(xs, &f32(sigmoid(logit(&1, w))))
end
