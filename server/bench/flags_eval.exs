# Remote flag evaluation (05 §4.4, §15): one flag, all flags of a 200-flag payload, and the 20 requested keys of a
# /f/v1/evaluate call (F3; the edge's HTTP and snapshot read are not included) against one context; variant
# `policy` (B5: a `policy` rule, step 7p, +0.5 µs p50 / +2 µs p99 over evaluate_one): the stored assignment from
# the eval profile's `$policy.` entry, and the explore arm.
# Run only when asked: `cd server && MIX_ENV=test mix run bench/flags_eval.exs` (Windows: `scripts/dmix run ...`).
# Writes medians and p99 (ns) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`.
alias Ket.Flags.{Eval, Expr, Payload}

out = System.get_env("KET_BENCH_OUT", "tmp/bench/flags_eval.json")
{:ok, c} = Expr.compile(~s|user.props.plan == "pro" && semver(app.version) >= semver("2.3.0")|)

rows =
  for i <- 1..200 do
    %{
      id: "flg_#{i}",
      key: "flag-#{i}",
      value_type: "string",
      variants: [%{"key" => "a", "value" => "A"}, %{"key" => "b", "value" => "B"}],
      salt: "salt#{i}",
      version: 1,
      enabled: true,
      off_variant: "a",
      default_serve: %{"rollout" => 50_000, "split" => [["a", 50_000], ["b", 50_000]]},
      rules: [%{"id" => "r1", "kir" => c.kir, "regex" => c.regex, "serve" => "b"}],
      targets: %{"b" => Enum.map(1..100, &"user-#{&1}")},
      prerequisites: if(i > 1, do: [%{"flag" => "flag-1", "variants" => ["a", "b"]}], else: []),
      locality: "local"
    }
  end

now = System.os_time(:millisecond)

policy = %{
  "key" => "bench",
  "salt" => "PoLsalt1",
  "status" => "active",
  "holdoutBp" => 500,
  "exploreBp" => 1000,
  "variants" => ["a", "b"],
  "exclude" => nil,
  "model" => 3,
  "modelAt" => now,
  "maxAgeMs" => 14 * 86_400_000
}

policy_row = %{
  hd(rows)
  | id: "flg_policy",
    key: "flag-policy",
    rules: [
      %{"id" => "r1", "kir" => c.kir, "regex" => c.regex, "serve" => "b"},
      %{
        "id" => "r2",
        "kir" => true,
        "regex" => %{},
        "policy" => %{"id" => "pol_bench", "fallback" => "a"}
      }
    ],
    prerequisites: [],
    locality: "server"
}

policy_row = Map.put(policy_row, :policies, %{"pol_bench" => policy})
loaded = Eval.load(Payload.build(rows ++ [policy_row], server: true).payload)

ctx = %{
  "user" => %{"appId" => "user-4242", "props" => %{"plan" => "free"}},
  "app" => %{"version" => "2.10.0"}
}

keys20 = for i <- 181..200, do: "flag-#{i}"

# user-2 is in the exploit arm of salt PoLsalt1 (bucket 69485), user-24 in its explore arm (23614)
assigned =
  put_in(ctx, ["user", "appId"], "user-2")
  |> put_in(["user", "kv"], %{
    "$policy.bench" => %{"m" => 3, "a" => %{"flag-policy" => "b"}, "at" => now}
  })

explore = put_in(ctx, ["user", "appId"], "user-24")

suite =
  Benchee.run(
    %{
      "evaluate_one" => fn -> Eval.evaluate(loaded, "flag-100", ctx) end,
      "evaluate_all_200" => fn -> Eval.evaluate_all(loaded, ctx) end,
      "evaluate_keys_20" => fn -> Eval.evaluate_all(loaded, ctx, keys: keys20) end,
      "policy_assigned" => fn -> Eval.evaluate(loaded, "flag-policy", assigned, now: now) end,
      "policy_explore" => fn -> Eval.evaluate(loaded, "flag-policy", explore, now: now) end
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
