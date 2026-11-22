# k6 load scenarios

Filled by roadmap #8, #20 and #73; flags and query scenarios follow their issues.

## Ingest: I1 (packed, 50 ev/req) and I2 (JSON, 1 ev/req)

Budgets (02 §16, reference node 4 vCPU / 8 GB / NVMe, edge role only, ClickHouse on its own node):

| Id | Scenario | Target | k6 thresholds |
|---|---|---|---|
| I1 (P1) | `SCENARIO=packed` | 100k ev/s = 2,000 req/s, p50 2 ms, p99 10 ms | `http_req_duration p(50)<2, p(99)<10` |
| I2 (P2) | `SCENARIO=json` | 15,000 req/s, p99 8 ms | `http_req_duration p(99)<8` |

Both also fail on any non-2xx and on any 503 or 429 (`ket_shed_503`): the edge answers 503 only above the WAL
threshold (02 §6.3), so a clean run proves it. Run k6 from a separate machine on the same network, never on the node.

Use several `sk_` keys: one sk is limited to 20,000 ev/s (02 §6.3) and 100k ev/s needs 5 at the limit, 6 with headroom. Create
them in an environment of the test install (dashboard, or the keys API), then:

```sh
node bench/fixtures/gen_ingest.ts            # writes bench/fixtures/out/{packed-50.bin,json-1.json}
cd bench/k6

# I1
KET_URL=https://ket.bench.example KET_KEYS=sk_a,sk_b,sk_c,sk_d,sk_e,sk_f SCENARIO=packed k6 run ingest.js

# I2
KET_URL=https://ket.bench.example KET_KEYS=sk_a,sk_b SCENARIO=json k6 run ingest.js
```

Knobs: `RATE` (req/s), `DURATION` (default 5m), `VUS` / `MAX_VUS`, `KET_FIXTURES` (fixture directory). The packed
scenario rewrites the 16-byte `batch_id` of the frame per request so the dedup cache does not answer for it.

## AI proxy: P9 / AI1 (non-streamed) and P10 / AI5 (streamed TTFT)

Budgets (01 §11.1, 04 §19, reference node 4 vCPU / 8 GB, `ai` role, client TLS terminated at the load balancer per
OD-59). Both scenarios read Ket's own time from the `server-timing: ket;dur=<ms>` header the proxy sets on every
proxied response (time spent before the response bytes, provider excluded).

| Id | Scenario | Target | k6 thresholds |
|---|---|---|---|
| P9 / AI1 | `ai_proxy_mock.js` | 2,500 req/s, 32 KB bodies, p50 2 ms, p99 10 ms added (AI1: 0.8 / 3 ms) | `ket_overhead_ms p(50)<2, p(99)<10` |
| P10 / AI5 | `ai_stream_mock.js` | 10,000 concurrent streams, TTFT overhead p50 1 ms, p99 5 ms (AI5: 0.5 / 3 ms) | `ket_ttft_overhead_ms p(50)<1, p(99)<5` |

Run the mock provider on its own machine (`elixir bench/mock-provider/run.exs --port 19400`), create an `openai`
provider with slug `mock` and base URL `http://<mock>:19400/v1` (any key), turn direct access on for the model ids
below (`ai_direct_models.set`), then:

```sh
cd bench/k6
KET_URL=https://ket.bench.example KET_KEY=ket_sk_... k6 run ai_proxy_mock.js
TARGET=direct MOCK_URL=http://mock.bench:19400/v1 k6 run ai_proxy_mock.js        # the delta baseline

# model id mock/gpt;chunks=100;chunk_ms=100 must have direct access on
KET_URL=https://ket.bench.example KET_KEY=ket_sk_... STREAMS=10000 k6 run ai_stream_mock.js
TARGET=direct MOCK_URL=http://mock.bench:19400/v1 STREAMS=10000 k6 run ai_stream_mock.js
```

Knobs: `RATE`, `DURATION`, `VUS` / `MAX_VUS`, `BODY_BYTES` (AI2 uses `BODY_BYTES=1048576 RATE=250`), `MODEL`,
`STREAMS`, `CHUNKS`, `CHUNK_MS`. Raise the node's `ulimit -n` above the stream count.

### With budgets on (roadmap #82: "P9/P10 hold with budgets on")

Run both scenarios again after giving the bench environment the full check path (04 §10.2, §10.3), so every
request reads the counters, reserves and takes rate-limit tokens. Limits are set high enough that nothing is
rejected (any 402/429 fails the run):

```sh
API=https://ket.bench.example/api/v1/environments/$ENV_ID/ai; AUTH="authorization: Bearer $KET_PAT"
curl -sH "$AUTH" -H 'content-type: application/json' -d '{"name":"env","scope":"env","period":"month","limit_cost_micros":1000000000000}' $API/budgets
curl -sH "$AUTH" -H 'content-type: application/json' -d '{"name":"key","scope":"key","period":"hour","limit_tokens":1000000000000,"mode":"strict"}' $API/budgets
curl -sH "$AUTH" -H 'content-type: application/json' -d '{"name":"key","scope":"key","rpm":100000000,"tpm":1000000000000,"concurrency":100000}' $API/rate-limits
KET_URL=https://ket.bench.example KET_KEY=ket_sk_... k6 run ai_proxy_mock.js
KET_URL=https://ket.bench.example KET_KEY=ket_sk_... STREAMS=10000 k6 run ai_stream_mock.js
```

The check alone (AI10, 2.5M checks/s/node, p50 2 µs, p99 10 µs) is `server/bench/ai_budget.exs`
(`cd server && mix run --no-start bench/ai_budget.exs`).
