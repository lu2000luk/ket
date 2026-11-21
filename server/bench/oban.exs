# S1 / P25 throughput (01 §14): end-to-end jobs/s through Oban on one adapter, insert to completion. Not run in CI.
#
#   cd server && MIX_ENV=test KET_TEST_DB=libsql   mix run bench/oban.exs      (SQLite file, target >= 500 jobs/s)
#   cd server && MIX_ENV=test KET_TEST_DB=postgres mix run bench/oban.exs      (target >= 2.5k jobs/s)
#
# Env: KET_BENCH_JOBS (default 5000), KET_BENCH_CONCURRENCY (default 50), KET_TEST_PG_DB (default ket_bench).
# On Windows prefix with scripts/dmix (`MIX_ENV=test KET_TEST_DB=libsql scripts/dmix run bench/oban.exs`).
defmodule Ket.Bench.Noop do
  use Oban.Worker, queue: :bench
  @impl true
  def perform(_job), do: :ok
end

import Ecto.Query

n = String.to_integer(System.get_env("KET_BENCH_JOBS", "5000"))
conc = String.to_integer(System.get_env("KET_BENCH_CONCURRENCY", "50"))

{url, repo_opts} =
  case System.get_env("KET_TEST_DB", "libsql") do
    "postgres" ->
      host = System.get_env("KET_DEPS_HOST", "127.0.0.1")
      db = System.get_env("KET_TEST_PG_DB", "ket_bench")
      {"postgres://ket:ket@#{host}:15432/#{db}", [pool_size: 20]}

    "libsql" ->
      dir = Path.join(System.tmp_dir!(), "ket_oban_bench_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      {"file:" <> Path.join(dir, "app.db"), [pool_size: 10]}
  end

{repo, opts} = Ket.Repo.config(url)

if repo == Ket.Repo.PG do
  repo.__adapter__().storage_down(opts)
  :ok = repo.__adapter__().storage_up(opts)
end

{:ok, _} = Ket.Repo.start_link([url: url] ++ repo_opts)
Ecto.Migrator.run(repo, [Ecto.Migrator.migrations_path(repo)], :up, all: true, log: false)

engine = if repo == Ket.Repo.PG, do: Oban.Engines.Basic, else: Oban.Engines.Lite

{:ok, _} =
  Oban.start_link(
    repo: repo,
    engine: engine,
    notifier: Oban.Notifiers.PG,
    peer: Oban.Peers.Global,
    stage_interval: 100,
    queues: [bench: conc]
  )

t0 = System.monotonic_time(:millisecond)

# one batch insert per 500 jobs, then wait for the queue to drain
for chunk <- Enum.chunk_every(1..n, 500),
    do: Oban.insert_all(Enum.map(chunk, fn _ -> Ket.Bench.Noop.new(%{}) end))

wait = fn wait ->
  if repo.aggregate(from(j in Oban.Job, where: j.state == "completed"), :count) < n,
    do: Process.sleep(20) && wait.(wait),
    else: :ok
end

wait.(wait)
secs = (System.monotonic_time(:millisecond) - t0) / 1000

IO.puts(
  "#{System.get_env("KET_TEST_DB", "libsql")}: #{n} jobs in #{Float.round(secs, 2)} s = #{round(n / secs)} jobs/s"
)
