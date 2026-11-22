# AI10 (04 §19): the budget + rate-limit check of one request, `Ket.AI.Budgets.admit/2` then `release/1`, on one
# core (target 2.5M checks/s/node, p50 2 µs, p99 10 µs). The snapshot holds a soft env budget, a per-user budget, a
# strict per-key budget and a per-user rpm/tpm/concurrency limit, so every path of the check runs. No database or
# ClickHouse: the limits come from `Ket.AI.Budgets.compile_rows/4` and the spend counters start empty.
# Writes medians and p99 (ns) to $KET_BENCH_OUT for `mix ket.bench.compare`.
#
#   cd server && mix run --no-start bench/ai_budget.exs     # Windows: scripts/dmix run --no-start bench/ai_budget.exs
alias Ket.AI.{Budget, Budgets, RateLimit, Spend}

out = System.get_env("KET_BENCH_OUT", "tmp/bench/ai_budget.json")
:erlang.system_flag(:schedulers_online, 1)

{:ok, _} = Application.ensure_all_started(:telemetry)

{:ok, _} =
  Supervisor.start_link([{Phoenix.PubSub, name: Ket.PubSub}, Ket.Cluster], strategy: :one_for_one)

{:ok, _} = Spend.start_link(tick_ms: 3_600_000, anti_entropy_ms: 3_600_000)
{:ok, _} = Budgets.Concurrency.start_link(sweep_ms: 3_600_000)

env = Ket.ID.generate("env")
key = Ket.ID.generate("key")
# the counters' ClickHouse base is "loaded": nothing to fetch
:ets.insert(:ket_ai_spend_meta, {{:loaded, env}})

budget = fn attrs ->
  struct(Budget, Map.merge(%{id: Ket.ID.generate("bdg"), env_id: env, enabled: true}, attrs))
end

limits =
  Budgets.compile_rows(
    env,
    [
      budget.(%{
        name: "env",
        scope: :env,
        period: :month,
        limit_cost_micros: 10_000_000_000,
        action: "block",
        alert_thresholds: [80]
      }),
      budget.(%{
        name: "user",
        scope: :user,
        period: :day,
        limit_tokens: 1_000_000_000,
        action: "block",
        alert_thresholds: []
      }),
      budget.(%{
        name: "key",
        scope: :key,
        scope_id: key,
        period: :hour,
        limit_tokens: 1_000_000_000_000,
        action: "block",
        mode: :strict,
        alert_thresholds: []
      })
    ],
    [
      struct(RateLimit, %{
        id: Ket.ID.generate("rtl"),
        env_id: env,
        name: "u",
        scope: :user,
        rpm: 1_000_000_000,
        tpm: 1_000_000_000_000,
        concurrency: 1_000,
        enabled: true
      })
    ],
    []
  )

snap = %{limits: limits, env: %{tz: "UTC", project_id: nil}}
users = for i <- 1..1_000, do: Ket.ID.derive_user(env, :app_user, "u#{i}")

check = fn ->
  r = %{
    env_id: env,
    project_id: nil,
    tz: "UTC",
    key_id: key,
    kind: :sk,
    user_id: Enum.random(users),
    alias_id: nil,
    model: "mock/gpt",
    est_tokens: 2_000,
    est_cost: 0
  }

  {:ok, adm} = Budgets.admit(snap, r)
  Budgets.release(Budgets.settle(adm, 1_500))
end

suite =
  Benchee.run(%{"budget_check" => check},
    warmup: 2,
    time: 10,
    memory_time: 0,
    print: [fancy_config: false]
  )

stats =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
