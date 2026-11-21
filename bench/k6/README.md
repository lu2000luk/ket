# k6 load scenarios

Filled by roadmap #8 and #20; flags, AI-proxy and query scenarios follow their issues.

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
