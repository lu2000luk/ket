# Pipeline smoke bench (01 §11.3): writes medians and p99 (ns) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`.
out = System.get_env("KET_BENCH_OUT", "tmp/bench/noop.json")

suite =
  Benchee.run(%{"sum_1k" => fn -> Enum.sum(1..1_000) end},
    time: 1,
    warmup: 0.5,
    print: [fancy_config: false]
  )

stats =
  Map.new(suite.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
