Benchee scripts, one per hot path (01 §11.3); filled by roadmap #8 and the perf-gated issues.

`wal_chaos.sh`: ClickHouse down 10 min under load, no data loss (02 §6.7). `cd server && bench/wal_chaos.sh [OUTAGE_S] [PAUSE_MS]`;
on Windows `KET_WAL_CHAOS_OUTAGE_S=600 KET_WAL_CHAOS_PAUSE_MS=50 MIX_ENV=test scripts/dmix test test/ket/ingest/wal_chaos_test.exs`.
The normal suite runs the same test with a 3 s outage.

`enrich_pipeline.exs`: `Ket.Ingest.Enrich.run/3` µs per event on KPK-decoded web batches (#24, part of I4). `cd server && MIX_ENV=test mix run --no-start bench/enrich_pipeline.exs` (Windows: `MIX_ENV=test scripts/dmix run --no-start bench/enrich_pipeline.exs`).
