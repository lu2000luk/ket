Benchee scripts, one per hot path (01 §11.3); filled by roadmap #8 and the perf-gated issues.

`wal_chaos.sh`: ClickHouse down 10 min under load, no data loss (02 §6.7). `cd server && bench/wal_chaos.sh [OUTAGE_S] [PAUSE_MS]`;
on Windows `KET_WAL_CHAOS_OUTAGE_S=600 KET_WAL_CHAOS_PAUSE_MS=50 MIX_ENV=test scripts/dmix test test/ket/ingest/wal_chaos_test.exs`.
The normal suite runs the same test with a 3 s outage.

`enrich_pipeline.exs`: `Ket.Ingest.Enrich.run/3` µs per event on KPK-decoded web batches (#24, part of I4). `cd server && MIX_ENV=test mix run --no-start bench/enrich_pipeline.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/enrich_pipeline.exs`).

`native/`: native offload harnesses, one per 01 §11.4 candidate (R-17, #147): `geoip`, `rowbinary_encode`, `murmur3`,
`ch_result_decode`, `git_pack`, `behavior_kernels` (B6). Not part of the `bench-micro` gate (it runs `bench/*.exs`
only) and run only when a developer is deciding a move: `just bench native`, or one script with
`cd server && MIX_ENV=test mix run --no-start bench/native/<name>.exs [quick]` (Windows: `MIX_ENV=test scripts/dmix run
--no-start bench/native/<name>.exs`). Recipe and decision rules: `docs/guides/self-hosting/profiling.md`.

`git/`: git budgets R17–R20 (03 §17, #158, #161): `advertise.exs` (200-ref advertisement), `push.exs` (one changed script),
`clone.exs` (50 scripts / 5 MB), in process through `KetWeb.PathDispatch`; `remote_sync.exs` (R20: a linked-remote sync from a local bare repo served by `git upload-pack`, needs `git`). Not in the `bench-micro` gate; run on request:
`cd server && KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test mix run bench/git/<name>.exs [quick]` (Windows:
`KET_APP_DB_URL=file:/tmp/ket-bench-git/app.db MIX_ENV=test scripts/dmix run bench/git/<name>.exs`).

`flags/hook_latency.exs`: `flags.evaluate:<key>` hook latency (#72, 05 §4.4 step 9; budget 20 ms per hook, 50 ms per
request, 03 §6.2): a 20-key evaluation with no hook, one hooked flag (cache miss and hit), five hooked flags and a
`.background` observer, through Dispatch and the Runtime against a stand-in workerd (Ket's overhead only). Not in the
`bench-micro` gate; run on request: `cd server && MIX_ENV=test mix run bench/flags/hook_latency.exs` (Windows:
`MIX_ENV=test scripts/dmix run bench/flags/hook_latency.exs`).
`authz.exs`: P29 (R-19, #145) API key authenticate + grant check for a key with 50 grants and a 20-CIDR allowlist, in memory (no DB). `cd server && MIX_ENV=test mix run --no-start bench/authz.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/authz.exs`).

`scripts_dispatch_branch.exs`: R16 (03 §21.7, #160) dispatch step 1b: no branch flag in scope, then one and three in-scope branch flags evaluated once plus the per-script pick. `cd server && MIX_ENV=test mix run --no-start bench/scripts_dispatch_branch.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/scripts_dispatch_branch.exs`).

`trace/overhead.exs`: request recording overhead (13 §20.4, #256): a span without a trace, a recorded 40-span AI-shaped request, the same past the 512-span cap, and the tail decision with an expression; in memory (no DB). Not in the `bench-micro` gate; run on request: `cd server && MIX_ENV=test mix run --no-start bench/trace/overhead.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/trace/overhead.exs`).

`send_pipeline.exs`: F14 (05 §11.3, #116) the send pipeline's decision (steps 1–8, the delivery row and its job; no provider send) for a transactional and a fully checked marketing email; budget 3 ms p50 / 20 ms p99. Needs the app with its repo, so it skips under the gate's `--no-start`; run on request: `cd server && KET_APP_DB_URL=file:/tmp/ket-bench-send/app.db MIX_ENV=test mix run bench/send_pipeline.exs [quick]` (Windows: `KET_APP_DB_URL=file:/tmp/ket-bench-send/app.db MIX_ENV=test scripts/dmix run bench/send_pipeline.exs`).

`messaging/crm_sync_diff.exs`: F20 (05 §15, #120) the Elixir side of a CRM sync diff page (1000 members x 10 properties against their state rows); a full run is 1000 pages plus the analytics and app-DB page reads, destination time excluded. Not in the `bench-micro` gate; run on request: `cd server && MIX_ENV=test mix run --no-start bench/messaging/crm_sync_diff.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/messaging/crm_sync_diff.exs`).

`journey_steps.exs`: F13 (05 §11.2, #117) journey steps per jobs node (one transaction per step: enrollment compare-and-set, next Step job, node counters) on a 20-node chain of branch and kv.set nodes; budget 5 ms p50 / 50 ms p99, PG >= 1k steps/s, SQLite >= 300 steps/s. Needs the app with its repo; run on request: `cd server && KET_APP_DB_URL=file:/tmp/ket-bench-journey/app.db MIX_ENV=test mix run bench/journey_steps.exs [quick]` (Windows: `KET_APP_DB_URL=file:/tmp/ket-bench-journey/app.db MIX_ENV=test scripts/dmix run bench/journey_steps.exs`).

`journey_trigger.exs`: F13b (05 §11.2, #117) trigger event (WAL form, through the FanOut hook) to the first journey step executed; budget 300 ms p50 / 2 s p99. Needs the app with its repo; run on request: `cd server && KET_APP_DB_URL=file:/tmp/ket-bench-jtrigger/app.db MIX_ENV=test mix run bench/journey_trigger.exs [quick]` (Windows: `KET_APP_DB_URL=file:/tmp/ket-bench-jtrigger/app.db MIX_ENV=test scripts/dmix run bench/journey_trigger.exs`).

`broadcast_enqueue.exs`: F16 (05 §15, #118) a broadcast run planned and enrolled for 1M synthetic recipients (plan pages of 1000, 50 pages per job, one insert_all per chunk with its first step jobs; step jobs not run); budget 10 min (Postgres) / 60 min (SQLite family). Needs the app with its repo; run on request: `cd server && KET_APP_DB_URL=file:/tmp/ket-bench-bcast/app.db MIX_ENV=test mix run bench/broadcast_enqueue.exs [quick]` (Windows: `KET_APP_DB_URL=file:/tmp/ket-bench-bcast/app.db MIX_ENV=test scripts/dmix run bench/broadcast_enqueue.exs`).
