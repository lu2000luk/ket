defmodule Ket.Behavior.KernelsTest do
  # Differential tests of the ket_native kernels against the Elixir oracle (01 §11.4, roadmap #148), plus the
  # chunking contract: no call above the work budget, normal scheduler only for small work.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Behavior.Kernels, as: K
  alias Ket.Behavior.KernelsOracle, as: O

  defp close?(a, b, tol), do: abs(a - b) <= tol * (1 + max(abs(a), abs(b)))

  defp assert_close(as, bs, tol) do
    as = List.flatten(as)
    bs = List.flatten(bs)
    assert length(as) == length(bs)

    for {a, b} <- Enum.zip(as, bs),
        do:
          assert(
            close?(a, b, tol),
            "#{inspect(a)} vs #{inspect(b)} (#{inspect(as)} vs #{inspect(bs)})"
          )
  end

  defp matrix(n, d, range \\ 10.0),
    do: map(list_of(float(min: -range, max: range), length: n * d), &K.pack/1)

  # normal rows with column scales 1, 4, 9, 16: a well separated spectrum, so components are comparable
  defp scaled(n, d) do
    map(integer(0..1_000_000), fn s ->
      rng = :rand.seed_s(:exsss, s)

      {vals, _} =
        Enum.map_reduce(0..(n * d - 1), rng, fn i, rng ->
          {z, rng} = :rand.normal_s(rng)
          k = rem(i, d) + 1
          {z * k * k, rng}
        end)

      K.pack(vals)
    end)
  end

  defp capture(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(id, [:ket, :behavior, :kernel], &__MODULE__.handle/4, me)

    try do
      result = fun.()
      {result, drain([])}
    after
      :telemetry.detach(id)
    end
  end

  def handle(_event, m, meta, me),
    do: if(self() == me, do: send(me, {:kernel, meta.kernel, meta.scheduler, m.work}))

  defp drain(acc) do
    receive do
      {:kernel, k, s, w} -> drain([{k, s, w} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "batch scoring" do
    property "score/4 matches the oracle, with bias and center" do
      check all(
              d <- integer(1..6),
              n <- integer(0..20),
              m <- integer(1..4),
              x <- matrix(n, d),
              w <- matrix(m, d),
              b <- matrix(m, 1),
              c <- matrix(d, 1),
              max_runs: 60
            ) do
        {:ok, plain} = K.score(x, d, w)
        assert_close(K.unpack(plain), O.affine(O.rows(x, d), O.rows(w, d)), 1.0e-6)

        {:ok, full} = K.score(x, d, w, bias: b, center: c)

        assert_close(
          K.unpack(full),
          O.affine(O.rows(x, d), O.rows(w, d), K.unpack(b), K.unpack(c)),
          1.0e-6
        )

        assert byte_size(full) == n * m * 4
      end
    end

    test "chunked scoring equals one call and never exceeds the budget" do
      x = K.pack(for i <- 1..300, do: :math.sin(i))
      w = K.pack(for i <- 1..12, do: :math.cos(i))
      {:ok, one} = K.score(x, 3, w)
      {{:ok, many}, calls} = capture(fn -> K.score(x, 3, w, work_per_call: 12) end)
      assert one == many
      assert length(calls) == 100
      assert Enum.all?(calls, fn {:affine, :normal, work} -> work <= 12 end)
    end

    test "large chunks go to the dirty scheduler" do
      x = K.pack(List.duplicate(0.5, 4000 * 16))
      w = K.pack(List.duplicate(0.25, 16 * 16))
      {{:ok, _}, calls} = capture(fn -> K.score(x, 16, w) end)
      assert [{:affine, :dirty, 1_024_000}] = calls
    end
  end

  describe "assignment and k-means" do
    property "assign/4 matches the oracle" do
      check all(
              d <- integer(1..5),
              n <- integer(0..25),
              k <- integer(1..5),
              x <- matrix(n, d),
              c <- matrix(k, d),
              max_runs: 60
            ) do
        {:ok, %{labels: l, distances: s}} = K.assign(x, d, c)
        {ol, os} = O.nearest(O.rows(x, d), O.rows(c, d))
        assert K.unpack_labels(l) == ol
        assert_close(K.unpack(s), os, 1.0e-6)
      end
    end

    property "kmeans/4 (k-means++ and Lloyd) matches the oracle" do
      check all(
              d <- integer(1..4),
              n <- integer(1..30),
              k <- integer(1..min(n, 4)),
              seed <- integer(0..1000),
              x <- matrix(n, d),
              max_runs: 60
            ) do
        {:ok, init} = K.kmeanspp(x, d, k, seed: seed)
        assert O.rows(init, d) == O.kmeanspp(O.rows(x, d), k, seed)

        {:ok, r} = K.kmeans(x, d, k, seed: seed, max_iter: 15)
        o = O.kmeans(O.rows(x, d), k, seed: seed, max_iter: 15)
        assert_close(K.unpack(r.centroids), o.centroids, 1.0e-6)
        assert close?(r.inertia, o.inertia, 1.0e-9)
        assert {r.iterations, r.converged, r.empty} == {o.iterations, o.converged, o.empty}
      end
    end

    test "k-means finds separated clusters, chunked one row per call" do
      blobs =
        for {cx, cy} <- [{0, 0}, {10, 10}, {-10, 10}],
            i <- 1..40,
            do: [cx + :math.sin(i), cy + :math.cos(i)]

      x = blobs |> List.flatten() |> K.pack()
      {:ok, whole} = K.kmeans(x, 2, 3, seed: 7)
      {{:ok, chunked}, calls} = capture(fn -> K.kmeans(x, 2, 3, seed: 7, work_per_call: 6) end)
      assert chunked.centroids == whole.centroids
      assert whole.converged
      assert Enum.all?(calls, fn {_, _, work} -> work <= 6 end)

      means =
        whole.centroids
        |> O.rows(2)
        |> Enum.map(fn [a, b] -> {round(a), round(b)} end)
        |> Enum.sort()

      assert means == [{-10, 10}, {0, 0}, {10, 10}]

      {:ok, %{labels: labels}} = K.assign(x, 2, whole.centroids)

      assert labels
             |> K.unpack_labels()
             |> Enum.chunk_every(40)
             |> Enum.map(&Enum.uniq/1)
             |> Enum.all?(&match?([_], &1))
    end

    test "an empty cluster keeps its centroid" do
      x = K.pack([0.0, 1.0, 2.0])
      {:ok, r} = K.kmeans(x, 1, 2, init: K.pack([1.0, 100.0]), max_iter: 3)
      assert K.unpack(r.centroids) == [1.0, 100.0]
      assert r.empty == 1
    end
  end

  describe "PCA" do
    property "moments/3 and pca/4 match the oracle" do
      check all(
              d <- integer(1..4),
              n <- integer((3 * d + 8)..40),
              seed <- integer(0..1000),
              x <- scaled(n, d),
              max_runs: 40
            ) do
        {:ok, m} = K.moments(x, d)
        om = O.moments(O.rows(x, d))
        assert m.count == om.count
        assert_close(K.unpack(m.mean), om.mean, 1.0e-5)
        assert_close(K.unpack(m.covariance), om.covariance, 1.0e-4)

        {:ok, p} = K.pca(x, d, d, seed: seed)
        op = O.pca(O.rows(x, d), d, seed: seed)
        assert_close(K.unpack(p.eigenvalues), op.eigenvalues, 1.0e-3)
        assert_close(K.unpack(p.explained), op.explained, 1.0e-3)

        for {a, b} <- Enum.zip(O.rows(p.components, d), op.components) do
          assert abs(Enum.zip_reduce(a, b, 0.0, fn x, y, s -> s + x * y end)) >= 0.999
        end
      end
    end

    test "recovers a known spectrum and projects onto it" do
      cov = K.pack([9.0, 0.0, 0.0, 0.0, 4.0, 0.0, 0.0, 0.0, 1.0])
      {:ok, p} = K.pca_covariance(cov, 3, 2)
      assert_close(K.unpack(p.eigenvalues), [9.0, 4.0], 1.0e-5)
      assert_close(K.unpack(p.explained), [9 / 14, 4 / 14], 1.0e-5)
      assert_close(K.unpack(p.components), [1.0, 0.0, 0.0, 0.0, 1.0, 0.0], 1.0e-4)
      assert p.converged == [true, true]

      model = %{mean: K.pack([1.0, 1.0, 1.0]), components: p.components}
      {:ok, z} = K.project(K.pack([3.0, 0.0, 5.0]), 3, model)
      assert_close(K.unpack(z), [2.0, -1.0], 1.0e-4)
    end

    test "components past the covariance's rank stay orthogonal to the earlier ones" do
      a = [1.0, 2.0, 3.0, 0.5, -1.5]
      cov = K.pack(for x <- a, y <- a, do: x * y)
      {:ok, p} = K.pca_covariance(cov, 5, 5)
      rows = O.rows(p.components, 5)

      for {u, i} <- Enum.with_index(rows), {w, j} <- Enum.with_index(rows), i < j do
        assert abs(Enum.zip_reduce(u, w, 0.0, fn x, y, s -> s + x * y end)) < 1.0e-3,
               "components #{i} and #{j}: #{inspect(rows)}"
      end
    end

    test "iterations are chunked across calls" do
      cov = K.pack([2.0, 1.9, 1.9, 2.0])

      {{:ok, p}, calls} =
        capture(fn -> K.pca_covariance(cov, 2, 1, work_per_call: 8, max_iter: 50) end)

      # one step per call: (1 + 1) · d · d = 8
      assert length(calls) > 2
      assert Enum.all?(calls, fn {:power_iterate, :normal, work} -> work <= 8 end)
      assert p.converged == [true]
      assert_close(K.unpack(p.eigenvalues), [3.9], 1.0e-4)
    end
  end

  describe "logistic regression" do
    property "logistic/4 and predict/4 match the oracle" do
      check all(
              d <- integer(1..3),
              n <- integer(10..40),
              x <- matrix(n, d, 2.0),
              y <- list_of(member_of([0.0, 1.0]), length: n),
              max_runs: 40
            ) do
        {:ok, r} = K.logistic(x, d, K.pack(y), max_iter: 50)
        o = O.logistic(O.rows(x, d), y, max_iter: 50)
        assert_close(K.unpack(r.weights), o.weights, 1.0e-4)
        assert close?(r.intercept, o.intercept, 1.0e-4)
        assert close?(r.objective, o.objective, 1.0e-6)
        assert r.converged == o.converged

        {:ok, p} = K.predict(x, d, r.weights)
        assert_close(K.unpack(p), O.predict(O.rows(x, d), K.unpack(r.weights)), 1.0e-6)
      end
    end

    test "learns the direction of a noisy linear rule" do
      xs = for i <- 1..200, do: [:math.sin(i * 1.3) * 3, :math.cos(i * 0.7) * 3]

      ys =
        for {[a, b], i} <- Enum.with_index(xs),
            do: if(a - b > 0 != (rem(i, 13) == 0), do: 1.0, else: 0.0)

      x = xs |> List.flatten() |> K.pack()
      {:ok, r} = K.logistic(x, 2, K.pack(ys), l2: 0.1)
      assert r.converged
      [wa, wb, _] = K.unpack(r.weights)
      assert wa > 0.5 and wb < -0.5
      {:ok, p} = K.predict(K.pack([3.0, -3.0, -3.0, 3.0]), 2, r.weights)
      [hi, lo] = K.unpack(p)
      assert hi > 0.9 and lo < 0.1
    end
  end

  describe "errors" do
    test "bad shapes and values are invalid_input" do
      assert {:error, %Ket.Error{code: :invalid_input}} = K.score(<<0, 0, 0>>, 1, K.pack([1.0]))

      assert {:error, %Ket.Error{code: :invalid_input}} =
               K.score(K.pack([1.0, 2.0]), 2, K.pack([1.0]))

      assert {:error, %Ket.Error{code: :invalid_input}} = K.score(K.pack([1.0]), 0, K.pack([1.0]))
      assert {:error, %Ket.Error{code: :invalid_input}} = K.kmeans(K.pack([1.0]), 1, 2)
      assert {:error, %Ket.Error{code: :invalid_input}} = K.moments(K.pack([1.0]), 1)

      assert {:error, %Ket.Error{code: :invalid_input}} =
               K.pca_covariance(K.pack([1.0, 0.0]), 1, 1)

      # d = 4096 passes the other kernels, but one power step is above the native cap: refused up front
      assert {:error, %Ket.Error{code: :invalid_input, details: %{work: 33_554_432}}} =
               K.pca_covariance(K.pack([1.0]), 4096, 1)

      assert {:error, %Ket.Error{code: :invalid_input}} =
               K.logistic(K.pack([1.0]), 1, K.pack([2.0]))

      assert {:error, %Ket.Error{code: :invalid_input}} =
               K.logistic(K.pack([1.0]), 1, K.pack([1.0]), l2: -1)

      nan = <<0, 0, 192, 127>>

      assert {:error, %Ket.Error{code: :invalid_input, details: %{reason: :non_finite}}} =
               K.score(nan, 1, K.pack([1.0]))
    end

    test "a passed deadline stops the loop" do
      x = K.pack(Enum.map(1..10, &(&1 * 1.0)))
      past = System.monotonic_time(:millisecond) - 1
      assert {:error, %Ket.Error{code: :deadline_exceeded}} = K.kmeans(x, 1, 2, deadline: past)
    end

    test "the NIF enforces the same work cap as Ket.Native.max_work/0" do
      one = K.pack([1.0])
      cap = Ket.Native.max_work()

      # d = 1 converges in one step, so the allowed call is cheap; (iters + 1) · d · d is the declared work
      assert {:ok, _, _, true, 1} = Ket.Native.power_iterate(one, 1, "", "", one, cap - 1, 0.0)
      assert {:error, :too_much_work} = Ket.Native.power_iterate(one, 1, "", "", one, cap, 0.0)
    end
  end
end
