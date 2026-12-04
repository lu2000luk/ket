# Request recording overhead (13 §20.4, #256): design targets ≤ 0.3 µs per span and ≤ 15 µs per request for a
# 40-span AI-shaped request, decision ≤ 10 µs. Cases: a request without a trace (the KET_TRACES=off / not-recorded
# path), a recorded 40-span request (nested spans, attributes, events, an aggregate, finish), the same over the
# span cap (512 → aggregates), and the tail decision with an expression. No DB: the settings are built in memory.
# WRITE ONLY: run on request, never in CI or by agents (owner rule).
#
#   cd server && MIX_ENV=test mix run --no-start bench/trace/overhead.exs
#   (Windows: MIX_ENV=test scripts/dmix run --no-start bench/trace/overhead.exs)
#
# Writes medians and p99 (ns) to $KET_BENCH_OUT as JSON for `mix ket.bench.compare`.
alias Ket.Trace
alias Ket.Traces.{Decide, Settings}

out = System.get_env("KET_BENCH_OUT", "tmp/bench/trace_overhead.json")

for t <- Decide.tables(),
    :ets.whereis(t) == :undefined,
    do: :ets.new(t, [:set, :public, :named_table])

ai_request = fn spans ->
  Trace.start(
    trace_id: :crypto.strong_rand_bytes(16),
    request_id: "req_bench",
    vars: %{"request.type" => "ai"}
  )

  Trace.span("ket.route", fn -> :ok end)

  Trace.span("ai.handle", fn ->
    for i <- 1..div(spans - 4, 2) do
      Trace.span("ai.route.stage", [stage: i], fn ->
        Trace.span("kex.eval", fn -> Trace.cached() end)
      end)
    end

    Trace.span("ai.upstream", [{"gen_ai.request.model", "gpt-5"}], fn ->
      Trace.event("first_byte")
      Trace.aggregate("ai.stream", 10_000, 2_000_000_000, 40_000_000)
    end)
  end)

  Trace.phase(:post_response)
  Trace.finish()
end

{:ok, {kir, head}} =
  Settings.load_expression("request.type == \"ai\" && response.duration_ms > 3000")

settings = %{
  key: "env_bench",
  enabled: true,
  percent: 5.0,
  expr: kir,
  head: head,
  expression: "x",
  always_keep_errors: true,
  slow_ms: nil,
  max_per_s: 1_000_000
}

trace = ai_request.(40)

trace = %{
  trace
  | vars: Map.merge(trace.vars, %{"response.status" => 200, "response.duration_ms" => 4100})
}

results =
  Benchee.run(
    %{
      "span, not recording" => fn -> Trace.span("x", fn -> :ok end) end,
      "request, 40 spans" => fn -> ai_request.(40) end,
      "request, 600 spans (cap 512)" => fn -> ai_request.(600) end,
      "decision with expression" => fn -> Decide.run(trace, settings) end
    },
    time: 3,
    warmup: 1,
    percentiles: [50, 99],
    print: [fast_warning: false]
  )

stats =
  Map.new(results.scenarios, fn s ->
    st = s.run_time_data.statistics
    {s.name, %{"median" => st.median, "p99" => st.percentiles[99]}}
  end)

File.mkdir_p!(Path.dirname(out))
File.write!(out, Jason.encode!(stats))
