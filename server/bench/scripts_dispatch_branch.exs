# R16 (03 §17, §21.7, #160): dispatch with branch routing, per in-scope branch flag (budget +1.5 µs p50, +5 µs p99;
# 0 with no branch flag in scope). Measures step 1b's work on one hook: the routing lookup with no flag in scope,
# then one and three in-scope branch flags evaluated once (Ket.Flags.Eval over the loaded server payload, as the
# snapshot read yields it) and the per-script pick (`Ket.Scripts.BranchRouting.pick/3`) over 5 routed scripts.
# Run only when asked: `cd server && MIX_ENV=test mix run --no-start bench/scripts_dispatch_branch.exs` (Windows:
# `MIX_ENV=test scripts/dmix run --no-start bench/scripts_dispatch_branch.exs`).
# Writes medians and p99 (ns) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`.
alias Ket.Flags.{Eval, Payload}
alias Ket.Scripts.BranchRouting

out = System.get_env("KET_BENCH_OUT", "tmp/bench/scripts_dispatch_branch.json")

flag = fn i ->
  %{
    id: "flg_#{i}",
    key: "route-#{i}",
    value_type: "branch",
    variants: [
      %{"key" => "off", "value" => nil},
      %{"key" => "a", "value" => "feature-#{i}"},
      %{"key" => "b", "value" => %{"base" => nil, "scripts" => %{"s1" => "exp-#{i}"}}}
    ],
    salt: "salt#{i}",
    version: 1,
    enabled: true,
    off_variant: "off",
    default_serve: %{
      "rollout" => 100_000,
      "split" => [["off", 50_000], ["a", 25_000], ["b", 25_000]]
    },
    rules: [],
    targets: %{},
    prerequisites: [],
    locality: "server"
  }
end

loaded = Eval.load(Payload.build(Enum.map(1..3, flag), server: true).payload)
ctx = %{"user" => %{"appId" => "user-4242", "id" => "usr_bench"}}
h = %{script: "s1", priority: 0, stable: %{deployment_id: "dpl_b"}}

entry = fn keys ->
  %{
    flags: keys,
    branches: %{"feature-1" => h, "feature-2" => h, "exp-1" => h, "exp-3" => :none}
  }
end

routing = %{"other.hook" => %{}}
slugs = for i <- 1..5, do: "s#{i}"

route = fn keys ->
  values =
    for {k, r} <- Eval.evaluate_all(loaded, ctx, keys: keys),
        into: %{},
        do: {k, r.value}

  e = entry.(keys)
  for s <- slugs, do: BranchRouting.pick(e, s, values)
end

suite =
  Benchee.run(
    %{
      "no_flag_in_scope" => fn -> Map.get(routing, "events.trigger:signup") end,
      "one_flag" => fn -> route.(["route-1"]) end,
      "three_flags" => fn -> route.(["route-1", "route-2", "route-3"]) end
    },
    time: 5,
    warmup: 1,
    print: [fancy_config: false]
  )

stats =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
