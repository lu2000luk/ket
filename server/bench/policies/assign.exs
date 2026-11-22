# B4 (policy assignment scoring, 10M users: ≤ 5 min ClickHouse, ≤ 1M changed users per run, User Store diff writes
# ≥ 20k/s on Postgres; 05 §15). WRITE ONLY: a harness, nobody runs it for a measurement until the benchmark is
# scheduled on the reference hardware. Not run in CI; see README.md.
#
#   cd server && KET_BENCH_CH_URL=http://ket:ket@127.0.0.1:18123/ket_bench_behavior mix run --no-start bench/policies/assign.exs
#   (Windows: scripts/dmix run --no-start bench/policies/assign.exs)
#   KV writes (needs the app and its Postgres app DB): KET_BENCH_KV=1 mix run bench/policies/assign.exs
#
# Env: KET_BENCH_CH_URL, KET_BENCH_ENV (as gen.exs), KET_BENCH_USERS (10_000_000 vectors written when the space has
# fewer), KET_BENCH_DIMS (256), KET_BENCH_ITER (3 measured runs), KET_BENCH_KV (0; 1 = also time KET_BENCH_KV_USERS
# (100_000) `$policy.` writes through Ket.UserKV).
#
# Scenarios: `policy_assign_full` (first run: every user scored, changed = the personalized ones), then
# `policy_assign_rerun` (same model a day later: hysteresis keeps everyone, nothing changes) and
# `policy_assign_kv` (User Store writes per second).

defmodule PolicyBench.Assign do
  @moduledoc false
  alias Ket.Policies.{Assign, Score}

  @budget_ch 5 * 60_000
  @space "00000000-0000-0000-0000-0000000000b5"
  @policy_uuid "00000000-0000-0000-0000-0000000000b6"

  def run do
    url = System.get_env("KET_BENCH_CH_URL", "http://ket:ket@127.0.0.1:18123/ket_bench_behavior")
    env = System.get_env("KET_BENCH_ENV", "00000000-0000-0000-0000-0000000000b1")
    users = String.to_integer(System.get_env("KET_BENCH_USERS", "10000000"))
    dims = String.to_integer(System.get_env("KET_BENCH_DIMS", "256"))
    iter = String.to_integer(System.get_env("KET_BENCH_ITER", "3"))

    opts = Ket.CH.conn_opts(url)
    db = Keyword.fetch!(opts, :database)
    {:ok, _} = Application.ensure_all_started(:ch)
    {:ok, conn} = Ch.start_link(Keyword.merge(opts, timeout: 3_600_000))
    ctx = %{conn: conn, database: db, canon_fn: "ket_canon_" <> db, env_id: env}

    vectors(conn, db, env, users, dims)

    names = for k <- 1..dims, do: "d#{k}"
    flags = for i <- 0..7, do: "f_#{i}"
    controls = Map.new(flags, &{&1, "off"})

    definition = %{
      "space" => Ket.ID.encode("bsp", Ecto.UUID.dump!(@space)),
      "candidates" =>
        Enum.map(flags, &%{"flag" => &1, "variants" => ["off", "a", "b"], "control" => "off"}),
      "dim_weights" => %{},
      "distance" => "sq_euclidean",
      "use_clusters" => false,
      "caps" => %{"f_0.b" => 0.1},
      "min_margin_z" => 1.0,
      "hysteresis" => 0.1,
      "min_dwell_days" => 7
    }

    # deterministic deltas and two targets over every dim
    :rand.seed(:exsss, {1, 2, 3})
    vec = fn -> for _ <- 1..dims, do: :rand.normal() * 0.1 end

    deltas =
      Map.new(flags, fn f ->
        {f,
         Map.new(["a", "b"], fn v ->
           {v, %{"exploitable" => true, "delta" => vec.(), "se" => List.duplicate(0.01, dims)}}
         end)}
      end)

    targets = [
      %{"key" => "t1", "weight" => 1.0, "t" => vec.(), "m" => List.duplicate(1.0, dims)},
      %{"key" => "t2", "weight" => 0.5, "t" => vec.(), "m" => List.duplicate(1.0, dims)}
    ]

    {scorers, meta} =
      Score.build(definition, controls, deltas, names, targets, [{0, List.duplicate(0.0, dims)}])

    IO.puts("#{length(scorers)} scorers over #{dims} dims")

    model = %Ket.Policies.Model{
      version: 1,
      space_model_version: 1,
      scorers: scorers,
      diagnostics: %{"scoring" => meta}
    }

    policy = %Ket.Policies.Policy{
      id: Ket.ID.encode("pol", Ecto.UUID.dump!(@policy_uuid)),
      key: "bench",
      definition: definition
    }

    now = System.os_time(:millisecond)

    base = %{
      env_id: nil,
      policy: policy,
      model: model,
      mode: :full,
      watermark: 0,
      write_kv: false
    }

    Ch.query!(conn, "DELETE FROM #{db}.policy_assignments WHERE policy_id = {p:UUID}", %{
      "p" => @policy_uuid
    })

    {:ok, first} = Assign.run(Map.merge(base, %{done_ms: 0, now_ms: now}), ctx)
    IO.puts("policy_assign_full (warm-up): #{first.scored} scored, #{first.changed} changed")

    for {name, done, at} <- [
          {"policy_assign_full", 0, &(now + &1)},
          {"policy_assign_rerun", now, &(now + 86_400_000 + &1)}
        ] do
      times =
        for i <- 1..iter do
          t0 = System.monotonic_time(:millisecond)
          {:ok, out} = Assign.run(Map.merge(base, %{done_ms: done, now_ms: at.(i)}), ctx)
          ms = System.monotonic_time(:millisecond) - t0
          IO.puts("  #{name}: #{out.scored} scored, #{out.changed} changed in #{ms} ms")
          ms
        end

      p50 = Enum.at(Enum.sort(times), div(iter, 2))
      IO.puts("#{name}: p50 #{p50} ms (budget #{@budget_ch} ms ClickHouse)")
    end

    if System.get_env("KET_BENCH_KV") == "1", do: kv(first)
  end

  # B4's diff writes: `$policy.` entries through the User Store owner (needs the app started on Postgres)
  defp kv(_first) do
    n = String.to_integer(System.get_env("KET_BENCH_KV_USERS", "100000"))
    env = System.get_env("KET_BENCH_KV_ENV") || raise "KET_BENCH_KV_ENV: an env_ id of the app DB"
    value = %{"m" => 1, "a" => %{"f_0" => "a"}, "at" => System.os_time(:millisecond)}
    t0 = System.monotonic_time(:millisecond)

    1..n
    |> Task.async_stream(
      fn i ->
        usr = Ket.ID.derive_user(env, :app_user, "bench-#{i}")
        Ket.UserKV.put_reserved(env, usr, "$policy.bench", value, idem: "bench:#{i}")
      end,
      max_concurrency: 16,
      ordered: false
    )
    |> Stream.run()

    ms = max(System.monotonic_time(:millisecond) - t0, 1)

    IO.puts(
      "policy_assign_kv: #{n} writes in #{ms} ms = #{div(n * 1000, ms)}/s (budget 20000/s on Postgres)"
    )
  end

  defp vectors(conn, db, env, users, dims) do
    %{rows: [[have]]} =
      Ch.query!(
        conn,
        "SELECT count() FROM #{db}.user_behavior_vectors WHERE env_id = {e:UUID} AND space_id = {s:UUID}",
        %{"e" => env, "s" => @space}
      )

    if have < users do
      t0 = System.monotonic_time(:millisecond)

      Ch.query!(
        conn,
        """
        INSERT INTO #{db}.user_behavior_vectors
          (env_id, space_id, model_version, window_end, user_id, vec, cluster, version)
        SELECT toUUID('#{env}'), toUUID('#{@space}'), 1, today() + 1,
          reinterpretAsUUID(sipHash128(concat('u:', toString(number)))),
          arrayMap(k -> toFloat32((cityHash64(number, k) % 2001) / 1000 - 1), range(#{dims})), 0, 1
        FROM numbers(#{users})
        """,
        [],
        settings: [insert_deduplicate: 0, max_execution_time: 3600]
      )

      IO.puts("#{users} vectors in #{System.monotonic_time(:millisecond) - t0} ms")
    end
  end
end

PolicyBench.Assign.run()
