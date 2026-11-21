# Remote flag evaluation (05 §4.4, §15): one flag, all flags of a 200-flag payload, and the 20 requested keys of a
# /f/v1/evaluate call (F3; the edge's HTTP and snapshot read are not included) against one context.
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

loaded = Eval.load(Payload.build(rows, server: true).payload)

ctx = %{
  "user" => %{"appId" => "user-4242", "props" => %{"plan" => "free"}},
  "app" => %{"version" => "2.10.0"}
}

keys20 = for i <- 181..200, do: "flag-#{i}"

suite =
  Benchee.run(
    %{
      "evaluate_one" => fn -> Eval.evaluate(loaded, "flag-100", ctx) end,
      "evaluate_all_200" => fn -> Eval.evaluate_all(loaded, ctx) end,
      "evaluate_keys_20" => fn -> Eval.evaluate_all(loaded, ctx, keys: keys20) end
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
