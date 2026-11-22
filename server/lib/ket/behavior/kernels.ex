defmodule Ket.Behavior.Kernels do
  @moduledoc """
  Behavior vector kernels on `Ket.Native` (02 §9.6, 05 §8.6, 01 §11.4): batch linear scoring and projection,
  nearest-centroid assignment, PCA (power iteration with deflation on the D × D covariance), k-means++ seeding with
  Lloyd iterations, and L2 logistic regression by Newton steps (propensity models, 05 §8.6.3).

  Matrices are binaries of packed little-endian `f32` rows (`n × d`, row-major); `pack/1` and `unpack/1` convert
  small artifacts. Every function chunks its rows so one NIF call does at most `:work_per_call` multiply-adds
  (default 10M, capped at `Ket.Native.max_work/0`, so a call stays ≤ 100 ms), picks the normal scheduler only for
  work ≤ 250k (about 1 ms) and loops in the caller, so a job can stop between calls (`:deadline`, a
  `System.monotonic_time(:millisecond)` value, or by exiting). Each call emits `[:ket, :behavior, :kernel]` with
  measurements `%{duration: native_time, work: multiply_adds}` and metadata `%{kernel: atom, scheduler: :normal |
  :dirty}`.

  Randomness (k-means++ picks, PCA start vectors) comes from `:rand` seeded with `:seed` (default 0), so a model is
  reproducible. Errors are `%Ket.Error{}`: `invalid_input` for bad shapes or values (details carry the NIF reason),
  `deadline_exceeded`, `native_work_exceeded` when a single row is above the per-call cap.
  """
  alias Ket.Native

  @default_work 10_000_000
  @normal_work 250_000

  @typedoc "Packed little-endian f32 rows."
  @type matrix :: binary()
  @type error :: {:error, Ket.Error.t()}
  @type opts :: [
          work_per_call: pos_integer(),
          deadline: integer(),
          seed: integer(),
          max_iter: pos_integer(),
          tol: float(),
          bias: matrix(),
          center: matrix(),
          init: matrix(),
          l2: number()
        ]

  @doc "Packs numbers as little-endian f32."
  @spec pack([number()]) :: matrix()
  def pack(values), do: for(v <- values, into: <<>>, do: <<v::float-32-little>>)

  @doc "Unpacks little-endian f32 values."
  @spec unpack(matrix()) :: [float()]
  def unpack(bin), do: for(<<v::float-32-little <- bin>>, do: v)

  @doc "Unpacks little-endian u32 values (cluster labels)."
  @spec unpack_labels(binary()) :: [non_neg_integer()]
  def unpack_labels(bin), do: for(<<v::unsigned-32-little <- bin>>, do: v)

  @doc """
  Batch linear scoring: `n × m` scores `bias[j] + Σ_k (x[i, k] − center[k]) · weights[j, k]` for `m × d` weights
  (05 §8.6.2 scorers). Options `:bias` (m values) and `:center` (d values) default to none.
  """
  @spec score(matrix(), pos_integer(), matrix(), opts()) :: {:ok, matrix()} | error()
  def score(x, d, weights, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         {:ok, m} <- shape(weights, d, "weights"),
         :ok <- in_range(m, 1, :infinity, "weights rows"),
         {:ok, bias} <- vector(Keyword.get(opts, :bias, <<>>), m, "bias", true),
         {:ok, center} <- vector(Keyword.get(opts, :center, <<>>), d, "center", true),
         {:ok, replies} <-
           concat(ctx, m * d, {:affine, :affine_dirty}, &[&1, d, weights, bias, center]) do
      {:ok, column(replies, 1)}
    end
  end

  @doc "Projects rows onto PCA components: `(x − mean) · componentsᵀ`, `n × dims`."
  @spec project(matrix(), pos_integer(), %{mean: matrix(), components: matrix()}, opts()) ::
          {:ok, matrix()} | error()
  def project(x, d, %{mean: mean, components: components}, opts \\ []),
    do: score(x, d, components, Keyword.put(opts, :center, mean))

  @doc "Nearest centroid of each row (ties to the lower index): u32 `labels` and f32 squared `distances`."
  @spec assign(matrix(), pos_integer(), matrix(), opts()) ::
          {:ok, %{labels: binary(), distances: matrix()}} | error()
  def assign(x, d, centroids, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         {:ok, k} <- shape(centroids, d, "centroids"),
         :ok <- in_range(k, 1, :infinity, "centroids rows"),
         {:ok, replies} <- concat(ctx, k * d, {:nearest, :nearest_dirty}, &[&1, d, centroids]) do
      {:ok, %{labels: column(replies, 1), distances: column(replies, 2)}}
    end
  end

  @doc "Row count, mean and sample covariance (`d × d`) of the rows; needs ≥ 2 rows."
  @spec moments(matrix(), pos_integer(), opts()) ::
          {:ok, %{count: pos_integer(), mean: matrix(), covariance: matrix()}} | error()
  def moments(x, d, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         :ok <- in_range(ctx.n, 2, :infinity, "rows"),
         {:ok, st} <-
           fold_chunks(ctx, d * d, <<>>, fn _start, rows, chunk, st ->
             args = [st, chunk, d]
             call({:moments_accumulate, :moments_accumulate_dirty}, rows * d * d, args, opts)
           end),
         {:ok, mean, cov, count} <- call(:moments_finalize, d * d, [st, d], opts) do
      {:ok, %{count: count, mean: mean, covariance: cov}}
    end
  end

  @doc """
  PCA of the rows: `moments/3`, then `pca_covariance/4`, plus `mean` and `count`. `components` is `dims × d`
  (unit rows, largest entry positive), `eigenvalues` and `explained` (share of the total variance) are `dims`
  values.
  """
  @spec pca(matrix(), pos_integer(), pos_integer(), opts()) :: {:ok, map()} | error()
  def pca(x, d, dims, opts \\ []) do
    with {:ok, m} <- moments(x, d, opts),
         {:ok, p} <- pca_covariance(m.covariance, d, dims, opts),
         do: {:ok, Map.merge(p, %{mean: m.mean, count: m.count})}
  end

  @doc """
  The top `dims` principal components of a `d × d` covariance by power iteration with deflation (02 §9.6). Options
  `:max_iter` (per component, default 300), `:tol` (`1 − |vₜ · vₜ₋₁|`, default 1.0e-9), `:seed`. `converged` lists
  per component whether it met `:tol` within `:max_iter`. Needs `2·d·(d + 2·(dims − 1)) ≤ Ket.Native.max_work/0`
  (one power step per native call), else `invalid_input`.
  """
  @spec pca_covariance(matrix(), pos_integer(), pos_integer(), opts()) ::
          {:ok,
           %{
             components: matrix(),
             eigenvalues: matrix(),
             explained: matrix(),
             total_variance: float(),
             converged: [boolean()],
             iterations: non_neg_integer()
           }}
          | error()
  def pca_covariance(cov, d, dims, opts \\ []) do
    with :ok <- step_fits(d, dims),
         {:ok, rows} <- shape(cov, d, "covariance"),
         :ok <- in_range(rows, d, d, "covariance rows"),
         :ok <- in_range(dims, 1, d, "dims") do
      run = %{
        cov: cov,
        d: d,
        max_iter: Keyword.get(opts, :max_iter, 300),
        tol: Keyword.get(opts, :tol, 1.0e-9) * 1.0,
        opts: opts
      }

      total = trace(cov, d)
      rng = :rand.seed_s(:exsss, Keyword.get(opts, :seed, 0))

      run
      |> components(dims, rng)
      |> case do
        {:ok, {comps, vals, conv, iters, _rng}} ->
          {:ok,
           %{
             components: comps,
             eigenvalues: vals,
             explained: explained(vals, total),
             total_variance: total,
             converged: Enum.reverse(conv),
             iterations: iters
           }}

        error ->
          error
      end
    end
  end

  defp components(run, dims, rng) do
    Enum.reduce_while(1..dims, {:ok, {<<>>, <<>>, [], 0, rng}}, fn _, {:ok, acc} ->
      case next_component(run, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp next_component(run, {comps, vals, conv, iters, rng}) do
    {v0, rng} = start_vector(run.d, rng)

    with {:ok, v, lambda, converged, steps} <- power(run, comps, vals, v0, run.max_iter, 0) do
      lambda = max(lambda, 0.0)
      {:ok, {comps <> v, vals <> pack([lambda]), [converged | conv], iters + steps, rng}}
    end
  end

  # chunked over iterations: one call runs as many steps as the work budget allows
  defp power(run, comps, vals, v, left, done) do
    %{cov: cov, d: d, tol: tol, opts: opts} = run
    per_step = d * (d + 2 * div(byte_size(comps), 4 * d))
    iters = min(max(left, 1), max(1, div(budget(opts), per_step) - 1))
    args = [cov, d, comps, vals, v, iters, tol]

    with {:ok, v, lambda, converged, steps} <-
           call({:power_iterate, :power_iterate_dirty}, (iters + 1) * per_step, args, opts) do
      if converged or steps >= left,
        do: {:ok, v, lambda, converged, done + steps},
        else: power(run, comps, vals, v, left - steps, done + steps)
    end
  end

  # one power step of the last component plus its Rayleigh multiply must fit one native call
  defp step_fits(d, dims) when is_integer(d) and is_integer(dims) and d > 0 and dims > 0 do
    work = 2 * d * (d + 2 * (dims - 1))

    if work <= Native.max_work(),
      do: :ok,
      else:
        invalid("d and dims need 2·d·(d + 2·(dims − 1)) ≤ #{Native.max_work()}", %{work: work})
  end

  defp step_fits(_d, _dims), do: :ok

  defp start_vector(d, rng) do
    {vals, rng} =
      Enum.map_reduce(1..d, rng, fn _, rng ->
        {u, rng} = :rand.uniform_real_s(rng)
        {2 * u - 1, rng}
      end)

    {pack(vals), rng}
  end

  defp trace(cov, d) do
    Enum.reduce(0..(d - 1), 0.0, fn i, acc ->
      <<v::float-32-little>> = binary_part(cov, (i * d + i) * 4, 4)
      acc + v
    end)
  end

  defp explained(vals, total) when total > 0,
    do: vals |> unpack() |> Enum.map(&(&1 / total)) |> pack()

  defp explained(vals, _total), do: :binary.copy(<<0::32>>, div(byte_size(vals), 4))

  @doc """
  k-means++ seeding (D² sampling, `:seed`): `k × d` initial centroids picked among the rows. Needs `1 ≤ k ≤ n`.
  """
  @spec kmeanspp(matrix(), pos_integer(), pos_integer(), opts()) :: {:ok, matrix()} | error()
  def kmeanspp(x, d, k, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         :ok <- in_range(k, 1, ctx.n, "k") do
      rng = :rand.seed_s(:exsss, Keyword.get(opts, :seed, 0))
      {u, rng} = :rand.uniform_real_s(rng)
      c0 = row(ctx, min(trunc(u * ctx.n), ctx.n - 1))

      with {:ok, dist} <- update_dist(ctx, [], c0),
           do: seed_rest(ctx, k - 1, [c0], dist, rng)
    end
  end

  defp seed_rest(_ctx, 0, centers, _dist, _rng),
    do: {:ok, centers |> Enum.reverse() |> IO.iodata_to_binary()}

  defp seed_rest(ctx, left, centers, dist, rng) do
    {u, rng} = :rand.uniform_real_s(rng)
    total = Enum.reduce(dist, 0.0, fn {_, _, _, t}, acc -> acc + t end)

    with {:ok, i} <- pick(ctx, dist, u, total),
         c = row(ctx, i),
         {:ok, dist} <- update_dist(ctx, dist, c),
         do: seed_rest(ctx, left - 1, [c | centers], dist, rng)
  end

  # dist: one {start, rows, min_sq_dist, sum} per chunk, aligned with fold_chunks at cost d
  defp update_dist(ctx, prev, center) do
    ctx
    |> fold_chunks(ctx.d, {[], prev}, fn start, rows, chunk, {acc, prev} ->
      {p, rest} =
        case prev do
          [{_, _, p, _} | rest] -> {p, rest}
          [] -> {<<>>, []}
        end

      args = [chunk, ctx.d, p, center]

      with {:ok, dist, total} <- call({:min_dist, :min_dist_dirty}, rows * ctx.d, args, ctx.opts),
           do: {:ok, {[{start, rows, dist, total} | acc], rest}}
    end)
    |> case do
      {:ok, {acc, _}} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  # every remaining row coincides with a center: uniform pick
  defp pick(ctx, _dist, u, total) when total <= 0, do: {:ok, min(trunc(u * ctx.n), ctx.n - 1)}

  defp pick(ctx, dist, u, total) do
    {start, rows, bin, target} = locate(dist, u * total, nil)

    with {:ok, i} <- call({:weighted_pick, :weighted_pick_dirty}, rows, [bin, target], ctx.opts),
         do: {:ok, start + i}
  end

  # the chunk whose running sum passes target, and the target within it; past the end (rounding) the last chunk
  # with weight, whose last positive row the NIF then returns
  defp locate([{start, rows, bin, t} | rest], target, last) do
    cond do
      t > 0 and target < t -> {start, rows, bin, target}
      t > 0 -> locate(rest, target - t, {start, rows, bin, t})
      true -> locate(rest, target, last)
    end
  end

  defp locate([], _target, last), do: last

  @doc """
  k-means: k-means++ seeding (or `:init`, `k × d` centroids), then Lloyd iterations until the largest squared
  centroid move is ≤ `:tol` (default 1.0e-6) or `:max_iter` passes (default 20). An empty cluster keeps its
  centroid. `inertia` is the last pass's sum of squared distances to the centroids it assigned to.
  """
  @spec kmeans(matrix(), pos_integer(), pos_integer(), opts()) ::
          {:ok,
           %{
             centroids: matrix(),
             inertia: float(),
             iterations: pos_integer(),
             converged: boolean(),
             empty: non_neg_integer()
           }}
          | error()
  def kmeans(x, d, k, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         :ok <- in_range(k, 1, ctx.n, "k"),
         {:ok, init} <- initial_centroids(x, d, k, opts) do
      lloyd(ctx, k, init, 1)
    end
  end

  defp initial_centroids(x, d, k, opts) do
    case Keyword.get(opts, :init) do
      nil -> kmeanspp(x, d, k, opts)
      c when is_binary(c) and byte_size(c) == 4 * k * d -> {:ok, c}
      _ -> invalid("init must be k × d packed f32 centroids")
    end
  end

  defp lloyd(ctx, k, c, it) do
    %{d: d, opts: opts} = ctx
    tol = Keyword.get(opts, :tol, 1.0e-6)

    with {:ok, st} <-
           fold_chunks(ctx, k * d, <<>>, fn _start, rows, chunk, st ->
             args = [st, chunk, d, c]
             call({:kmeans_accumulate, :kmeans_accumulate_dirty}, rows * k * d, args, opts)
           end),
         {:ok, c2, shift, inertia, empty} <- call(:kmeans_finalize, k * d, [st, c, d], opts) do
      if shift <= tol or it >= Keyword.get(opts, :max_iter, 20) do
        {:ok,
         %{centroids: c2, inertia: inertia, iterations: it, converged: shift <= tol, empty: empty}}
      else
        lloyd(ctx, k, c2, it + 1)
      end
    end
  end

  @doc """
  L2 logistic regression by Newton steps (IRLS): `y` holds one label in [0, 1] per row. Options `:l2` (default
  1.0; the intercept is not penalized), `:max_iter` (default 25), `:tol` on the step norm (default 1.0e-5),
  `:init` (`d + 1` weights). `weights` is `d + 1` values, intercept last, as `predict/4` takes them; `objective`
  is the penalized log loss at the last evaluated weights.
  """
  @spec logistic(matrix(), pos_integer(), matrix(), opts()) ::
          {:ok,
           %{
             weights: matrix(),
             intercept: float(),
             iterations: pos_integer(),
             converged: boolean(),
             objective: float()
           }}
          | error()
  def logistic(x, d, y, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         :ok <- in_range(ctx.n, 1, :infinity, "rows"),
         {:ok, y} <- vector(y, ctx.n, "y", false),
         {:ok, w} <- vector(Keyword.get(opts, :init, zeros(d + 1)), d + 1, "init", false),
         {:ok, l2} <- non_negative(Keyword.get(opts, :l2, 1.0), "l2") do
      newton(Map.merge(ctx, %{y: y, l2: l2}), w, 1)
    end
  end

  defp newton(ctx, w, it) do
    %{d: d, y: y, l2: l2, opts: opts} = ctx
    p = d + 1

    with {:ok, st} <-
           fold_chunks(ctx, p * p, <<>>, fn start, rows, chunk, st ->
             args = [st, chunk, d, binary_part(y, start * 4, rows * 4), w]
             call({:logreg_accumulate, :logreg_accumulate_dirty}, rows * p * p, args, opts)
           end),
         {:ok, w2, step, objective} <- call(:logreg_step, p * p * p, [st, w, d, l2], opts) do
      tol = Keyword.get(opts, :tol, 1.0e-5)

      if step <= tol or it >= Keyword.get(opts, :max_iter, 25) do
        skip = d * 4
        <<_::binary-size(^skip), intercept::float-32-little>> = w2

        {:ok,
         %{
           weights: w2,
           intercept: intercept,
           iterations: it,
           converged: step <= tol,
           objective: objective
         }}
      else
        newton(ctx, w2, it + 1)
      end
    end
  end

  @doc "Logistic probabilities `σ(w · [x, 1])` per row for `d + 1` weights (intercept last)."
  @spec predict(matrix(), pos_integer(), matrix(), opts()) :: {:ok, matrix()} | error()
  def predict(x, d, weights, opts \\ []) do
    with {:ok, ctx} <- ctx(x, d, opts),
         {:ok, w} <- vector(weights, d + 1, "weights", false),
         {:ok, replies} <-
           concat(ctx, d + 1, {:logreg_predict, :logreg_predict_dirty}, &[&1, d, w]) do
      {:ok, column(replies, 1)}
    end
  end

  # --- chunking and calls ---

  defp ctx(x, d, opts) do
    with {:ok, n} <- shape(x, d, "x"), do: {:ok, %{x: x, d: d, n: n, opts: opts}}
  end

  defp row(%{x: x, d: d}, i), do: binary_part(x, i * 4 * d, 4 * d)

  defp budget(opts),
    do: opts |> Keyword.get(:work_per_call, @default_work) |> max(1) |> min(Native.max_work())

  # Folds fun.(start_row, rows, chunk, acc) -> {:ok, acc} | error over row chunks of at most the work budget.
  defp fold_chunks(%{x: x, d: d, n: n, opts: opts}, cost_per_row, acc, fun) do
    cost = max(cost_per_row, 1)

    if cost > Native.max_work() do
      {:error,
       Ket.Error.new(:native_work_exceeded, "one row is above the native per-call work cap", %{
         work: cost
       })}
    else
      per = max(1, div(budget(opts), cost))

      Enum.reduce_while(0..(n - 1)//per, {:ok, acc}, fn start, {:ok, acc} ->
        rows = min(per, n - start)
        fun.(start, rows, binary_part(x, start * 4 * d, rows * 4 * d), acc) |> continue()
      end)
    end
  end

  defp continue({:ok, acc}), do: {:cont, {:ok, acc}}
  defp continue(error), do: {:halt, error}

  # Calls kernel on every chunk with args_fun.(chunk); the {:ok, ...} replies in row order.
  defp concat(ctx, cost_per_row, kernel, args_fun) do
    ctx
    |> fold_chunks(cost_per_row, [], fn _start, rows, chunk, acc ->
      prepend(call(kernel, rows * cost_per_row, args_fun.(chunk), ctx.opts), acc)
    end)
    |> case do
      {:ok, replies} -> {:ok, Enum.reverse(replies)}
      error -> error
    end
  end

  defp prepend({:error, _} = error, _acc), do: error
  defp prepend(reply, acc), do: {:ok, [reply | acc]}

  defp column(replies, i), do: replies |> Enum.map(&elem(&1, i)) |> IO.iodata_to_binary()

  defp call(fun, work, args, opts) when is_atom(fun), do: run(fun, fun, :dirty, work, args, opts)

  defp call({normal, dirty}, work, args, opts) do
    if work <= @normal_work,
      do: run(normal, normal, :normal, work, args, opts),
      else: run(normal, dirty, :dirty, work, args, opts)
  end

  defp run(kernel, fun, scheduler, work, args, opts) do
    with :ok <- check_deadline(opts) do
      t0 = System.monotonic_time()
      result = apply(Native, fun, args)

      :telemetry.execute(
        [:ket, :behavior, :kernel],
        %{duration: System.monotonic_time() - t0, work: work},
        %{kernel: kernel, scheduler: scheduler}
      )

      case result do
        {:error, reason} -> native_error(kernel, reason)
        ok -> ok
      end
    end
  end

  defp check_deadline(opts) do
    case Keyword.get(opts, :deadline) do
      nil ->
        :ok

      t when is_integer(t) ->
        if System.monotonic_time(:millisecond) < t,
          do: :ok,
          else: {:error, Ket.Error.new(:deadline_exceeded, "the kernel loop passed its deadline")}
    end
  end

  defp native_error(kernel, :too_much_work),
    do:
      {:error,
       Ket.Error.new(:native_work_exceeded, "a native call was above the work cap", %{
         kernel: kernel
       })}

  defp native_error(kernel, reason),
    do: invalid(message(reason), %{kernel: kernel, reason: reason})

  defp message(:bad_length), do: "a binary is not a whole number of packed values"
  defp message(:bad_shape), do: "the matrices do not have matching shapes"
  defp message(:non_finite), do: "an input value is NaN or infinite"
  defp message(:bad_argument), do: "a scalar argument is out of range"
  defp message(:singular), do: "the data does not determine the model (raise l2)"
  defp message(other), do: "native kernel error #{inspect(other)}"

  # --- validation ---

  defp shape(bin, d, what) when is_binary(bin) and is_integer(d) and d >= 1 do
    if d <= Native.max_dim() and rem(byte_size(bin), 4 * d) == 0,
      do: {:ok, div(byte_size(bin), 4 * d)},
      else: invalid("#{what} is not a whole number of #{d}-wide packed f32 rows")
  end

  defp shape(_bin, _d, what),
    do: invalid("#{what} must be packed f32 rows with a positive integer width")

  defp vector(<<>>, _len, _what, true), do: {:ok, <<>>}

  defp vector(bin, len, _what, _optional) when is_binary(bin) and byte_size(bin) == 4 * len,
    do: {:ok, bin}

  defp vector(_bin, len, what, _optional), do: invalid("#{what} must be #{len} packed f32 values")

  defp in_range(v, min, max, _what)
       when is_integer(v) and v >= min and (max == :infinity or v <= max),
       do: :ok

  defp in_range(_v, min, max, what), do: invalid("#{what} must be an integer in #{min}..#{max}")

  defp non_negative(v, _what) when is_number(v) and v >= 0, do: {:ok, v * 1.0}
  defp non_negative(_v, what), do: invalid("#{what} must be a non-negative number")

  defp zeros(n), do: :binary.copy(<<0::32>>, n)

  defp invalid(message, details \\ %{}),
    do: {:error, Ket.Error.new(:invalid_input, message, details)}
end
