# Identity processing throughput (02 §8.3 budget, 01 P27): >= 20k identify ops/s per env through
# `Ket.Users.Identity.process/3` (32 partition owners on Ket.Shard, ClickHouse override writes). Not run in CI.
#
#   cd server && MIX_ENV=test KET_TEST_DB=postgres KET_TEST_PG_DB=ket_bench mix run bench/identity.exs
#   (Windows: MIX_ENV=test KET_TEST_DB=postgres KET_TEST_PG_DB=ket_bench scripts/dmix run bench/identity.exs)
#
# Env: KET_BENCH_OPS (default 200000), KET_BENCH_CLIENTS (concurrent request processes, default 64),
# KET_BENCH_BATCH (identify events per call, default 1 = one SDK request), KET_DEPS_HOST (default 127.0.0.1).
# Every op identifies a fresh anonymous id (the worst case: each needs a ClickHouse lookup). Prints ops/s, call
# p50/p99 and checks that ClickHouse holds exactly one override per op. Uses its own ClickHouse database, dropped after.
alias Ket.Analytics.CH.Migrator

ops = String.to_integer(System.get_env("KET_BENCH_OPS", "200000"))
clients = String.to_integer(System.get_env("KET_BENCH_CLIENTS", "64"))
batch = String.to_integer(System.get_env("KET_BENCH_BATCH", "1"))
host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

{url, repo_opts} =
  case System.get_env("KET_TEST_DB", "libsql") do
    "postgres" ->
      db = System.get_env("KET_TEST_PG_DB", "ket_bench")
      {"postgres://ket:ket@#{host}:15432/#{db}", [pool_size: 20]}

    "libsql" ->
      dir =
        Path.join(System.tmp_dir!(), "ket_identity_bench_#{System.unique_integer([:positive])}")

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

conn = [hostname: host, port: 18_123, username: "ket", password: "ket"]
db = "bench_identity_#{System.unique_integer([:positive])}"
canon = "ket_canon_#{db}"
{:ok, admin} = Ch.start_link(conn)

Migrator.run(admin,
  database: db,
  path: Path.expand("../priv/ch/migrations", __DIR__),
  canon_fn: canon,
  dict_user: "ket",
  dict_password: "ket"
)

{:ok, pool} = Ch.start_link(conn ++ [database: db, pool_size: 32])
Application.put_env(:ket, Ket.Users, ch: pool)

env = Ket.ID.generate("env")
ctx = %{env_id: env, key_kind: :pk}
calls = div(ops, batch)

event = fn i ->
  {"$identify", 0, "anon-#{i}", "user-#{i}", nil, nil, 0, <<0::128>>, "{}", nil, nil, [], [],
   false}
end

try do
  IO.puts("identity bench: #{calls * batch} ops, #{clients} clients, #{batch} per call")
  t0 = System.monotonic_time(:microsecond)

  latencies =
    0..(calls - 1)
    |> Task.async_stream(
      fn c ->
        events = for i <- (c * batch)..(c * batch + batch - 1), do: event.(i)
        {us, res} = :timer.tc(fn -> Ket.Users.Identity.process(env, events, ctx) end)

        case res do
          {:ok, results} ->
            if Enum.all?(results, &(&1.status == :merged)), do: us, else: {:unmerged, us}

          {:error, e} ->
            {:error, e}
        end
      end,
      max_concurrency: clients,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.map(fn {:ok, r} -> r end)

  failed = Enum.reject(latencies, &is_integer/1)
  if failed != [], do: IO.puts("FAILED calls: #{length(failed)}, first: #{inspect(hd(failed))}")
  latencies = latencies |> Enum.filter(&is_integer/1) |> Enum.sort()

  wall = System.monotonic_time(:microsecond) - t0
  pct = fn p -> Enum.at(latencies, min(length(latencies) - 1, trunc(length(latencies) * p))) end

  IO.puts("ops/s: #{round(calls * batch / (wall / 1_000_000))} (target >= 20000)")
  IO.puts("call p50 #{pct.(0.5) / 1000} ms, p99 #{pct.(0.99) / 1000} ms")

  [[n]] =
    Ch.query!(pool, "SELECT uniqExact(from_user_id) FROM user_id_overrides").rows

  IO.puts("overrides in ClickHouse: #{n} (expected #{calls * batch})")
after
  Ch.query!(admin, "DROP FUNCTION IF EXISTS #{canon}")
  Ch.query!(admin, "DROP DATABASE IF EXISTS #{db}")
end
