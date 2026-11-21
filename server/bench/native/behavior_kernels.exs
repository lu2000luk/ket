# B6 (05 §15, 01 §11.4, 10-decisions ADR-52): `Ket.Native` behavior kernels through `Ket.Behavior.Kernels`.
# Budgets: k-means++ + Lloyd on 100k × 64, K = 32, 20 iterations <= 3 s; PCA of a D = 256 covariance <= 200 ms
# (dirty CPU, est.); every NIF call <= 100 ms. Also timed (no budget row yet): batch scoring of 100k × 64 vectors by
# 64 linear scorers (B4's in-Elixir path), assignment to 32 centroids, the 100k × 256 covariance pass, and an L2
# logistic fit on 100k × 64 (05 §8.6.3 propensity). The per-call maximum comes from the
# [:ket, :behavior, :kernel] telemetry event. Not run in CI.
#
#   cd server && MIX_ENV=test mix run --no-start bench/native/behavior_kernels.exs     (or: just bench native)
#   Windows: MIX_ENV=test scripts/dmix run --no-start bench/native/behavior_kernels.exs
#   ... behavior_kernels.exs quick                                                   # smoke run (10k rows)
#
# Fixture vectors: bench/fixtures/native/fixtures.exs `behavior/4` (seeded Gaussian blobs).
Code.require_file("../../../bench/fixtures/native/fixtures.exs", __DIR__)
alias Ket.Bench.NativeFixtures, as: F
alias Ket.Behavior.Kernels, as: K

# one scheduler of each kind, as a job sees on a busy node
:erlang.system_flag(:schedulers_online, 1)
:erlang.system_flag(:dirty_cpu_schedulers_online, 1)

n = if F.quick?(), do: 10_000, else: 100_000
v64 = F.behavior(n, 64, 32)
v256 = F.behavior(n, 256, 16, 2)
{:ok, %{covariance: cov256}} = K.moments(v256.x, 256)
{:ok, init} = K.kmeanspp(v64.x, 64, 32, seed: 1)
scorers = F.behavior(64, 64, 1, 3).x
bias = K.pack(List.duplicate(0.0, 64))

# max nanoseconds of one NIF call per kernel, across the whole run
:ets.new(:b6_calls, [:named_table, :public])

:telemetry.attach(
  "b6",
  [:ket, :behavior, :kernel],
  fn _, %{duration: d}, %{kernel: k}, _ ->
    ns = System.convert_time_unit(d, :native, :nanosecond)

    case :ets.lookup(:b6_calls, k) do
      [{_, max}] when max >= ns -> :ok
      _ -> :ets.insert(:b6_calls, {k, ns})
    end
  end,
  nil
)

suite =
  Benchee.run(
    %{
      "B6 kmeans 100k x 64, K=32, 20 iter" => fn ->
        {:ok, _} = K.kmeans(v64.x, 64, 32, seed: 1, max_iter: 20, tol: 0.0)
      end,
      "B6 pca D=256, 32 components" => fn ->
        {:ok, _} = K.pca_covariance(cov256, 256, 32, seed: 1)
      end,
      "kmeans++ seeding 100k x 64, K=32" => fn ->
        {:ok, _} = K.kmeanspp(v64.x, 64, 32, seed: 1)
      end,
      "assign 100k x 64 to 32" => fn -> {:ok, _} = K.assign(v64.x, 64, init) end,
      "score 100k x 64 by 64 scorers" => fn ->
        {:ok, _} = K.score(v64.x, 64, scorers, bias: bias)
      end,
      "moments 100k x 256" => fn -> {:ok, _} = K.moments(v256.x, 256) end,
      "logistic 100k x 64" => fn -> {:ok, _} = K.logistic(v64.x, 64, v64.y, l2: 1.0) end
    },
    F.bench_opts(time: if(F.quick?(), do: 0.05, else: 30))
  )

stats = F.write_stats(suite, "behavior_kernels")
budgets = %{"B6 kmeans 100k x 64, K=32, 20 iter" => 3_000, "B6 pca D=256, 32 components" => 200}

IO.puts("\nB6 (budgets in ms; every call <= 100 ms):")

for {name, %{"median" => med, "p99" => p99}} <- Enum.sort(stats) do
  verdict =
    case budgets[name] do
      nil -> ""
      b when p99 <= b * 1_000_000 -> " -> holds (<= #{b} ms)"
      b -> " -> MISS (> #{b} ms)"
    end

  IO.puts(
    "  #{name}: median #{Float.round(med / 1_000_000, 1)} ms, p99 #{Float.round(p99 / 1_000_000, 1)} ms#{verdict}"
  )
end

for {k, ns} <- :ets.tab2list(:b6_calls) |> Enum.sort() do
  IO.puts(
    "  longest #{k} call: #{Float.round(ns / 1_000_000, 2)} ms#{if ns > 100_000_000, do: " -> MISS (> 100 ms)", else: ""}"
  )
end
