#!/usr/bin/env sh
# Chaos: ClickHouse down for 10 min under ingest load -> no acknowledged event lost or duplicated (02 §6.7, 01 §6.3).
# Runs Ket.Ingest.WALChaosTest (edge router -> disk WAL -> batchers -> dev ClickHouse) with a long outage; needs the
# dev deps (deploy/compose/dev-deps.yml). Args: outage seconds (default 600), pause between a writer's batches in ms
# (default 50, about 1.6k events/s; 0 is flat out).
#   cd server && bench/wal_chaos.sh [OUTAGE_S] [PAUSE_MS]
#   (Windows, from the repo root: KET_WAL_CHAOS_OUTAGE_S=600 KET_WAL_CHAOS_PAUSE_MS=50 MIX_ENV=test \
#      scripts/dmix test test/ket/ingest/wal_chaos_test.exs)
set -e
cd "$(dirname "$0")/.."
KET_WAL_CHAOS_OUTAGE_S=${1:-600} KET_WAL_CHAOS_PAUSE_MS=${2:-50} MIX_ENV=test \
  exec mix test test/ket/ingest/wal_chaos_test.exs
