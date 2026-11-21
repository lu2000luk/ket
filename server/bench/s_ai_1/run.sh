#!/usr/bin/env sh
# S-AI-1 on the 4 CPU / 8 GB reference limits: server/bench/s_ai_1/run.sh N [--rate 10 --seconds 60 ...]
# Needs Docker (Linux container). For N=10000 see docs/spikes/S-AI-1.md (OS limits).
cd "$(dirname "$0")/../../.." || exit 1
DMIX_DOCKER_ARGS="--cpus 4 --memory 8g --ulimit nofile=1048576:1048576" exec scripts/dmix run --no-start bench/s_ai_1/run.exs "$@"
