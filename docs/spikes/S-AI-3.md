# Spike S-AI-3: custom provider streaming

Roadmap #139, issue OXU-278. Sources: 04 §4.4 (latency budget, batching), §19 (S-AI-3, AI23 to AI25).

**Status: harness built, not run. No number is published yet.** Owner rule: no benchmark or load runs during
development; the run happens on the reference node (4 vCPU / 8 GB / NVMe, OD-39) at the end of the milestone. Until
then AI25 stays at the plan's estimate (100 to 250 concurrent streams per workerd process) and is not a gate.

## Question

How many concurrent `custom` provider streams at 10 chunks/s can one workerd process convert, at which
`stream_batch_ms`, and what does the first chunk cost?

## Pass criteria (04 §19)

- AI25 holds (at least 100 streams per workerd process) with p99 `convertStream` ≤ 50 ms and no watchdog kills.
- AI24: first-chunk overhead ≤ 2 ms p50 / 15 ms p99 over the mock's own stream.
- Fallback: publish the highest concurrency that passes and the batch window it needs.

## What is built (#139)

| Part | Where |
|---|---|
| The streaming path | `KetWeb.AI.Proxy` (custom branch) and `Ket.AI.Adapter.Custom`: upstream SSE parsed into events, the first batch flushed at once, later ones coalesced for `stream_batch_ms` (default 25, 1 to 250) or 64 events / 256 KB per `convertStream` call, state round-tripped (≤ 4 KB), one final call with `final: true` |
| Mock upstream | `bench/mock-provider` `POST /custom/generate` (SSE `event: token` per chunk, `event: done` with tokens); `chunks`, `chunk_ms`, `ttft` knobs on the model id |
| Conversion script | `bench/ai_custom_stream/mock_convert.js` (OpenAI Chat ↔ the mock's format). The plan names the shipped Vertex template; templates arrive with #84, so the spike uses this script, which does the same per-event work (parse, re-encode, emit) |
| Load client | `bench/ai_custom_stream/run.exs` (Mint; TTFB, first chunk, inter-chunk gaps, completion) |
| Non-stream and TTFB scenarios | `bench/k6/ai_custom_provider.js` (AI23), `bench/k6/ai_custom_stream.js` (AI24) |

## Run (owner, reference node)

```sh
elixir bench/mock-provider/run.exs --port 19400                      # load machine
# Ket: KET_WORKERD_PROCS=1; provider mockc with settings.stream_batch_ms = 10, then 25, then 100
for n in 50 100 250; do
  elixir bench/ai_custom_stream/run.exs --url https://ket.bench.example --key ket_sk_... \
    --streams $n --model "mockc/m;chunks=100;chunk_ms=100" --seconds 300
done
```

Record per (batch window, streams): finished streams, first_chunk_ms p50/p99, gap_ms p99, `convertStream` p99 from
`[:ket, :scripts, :invoke]` (hook `ai.provider.convertStream:mockc`), watchdog kills, and workerd CPU.

## Result

Not run (see Status). Fill the table below from the run:

| stream_batch_ms | streams | finished | first_chunk p50 / p99 | convertStream p99 | kills |
|---|---|---|---|---|---|
| 10 | 50 / 100 / 250 | | | | |
| 25 | 50 / 100 / 250 | | | | |
| 100 | 50 / 100 / 250 | | | | |
