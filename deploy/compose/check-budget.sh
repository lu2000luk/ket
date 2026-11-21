#!/usr/bin/env bash
# Boots the single-node stack N times from empty volumes; reports boot-to-ready p99 and idle RSS of
# the ket container against the budget (01 §11.1: P24 boot <= 15 s p99, P23 idle <= 350 MB).
# Usage: ./check-budget.sh [N=10]   Reads .env; KET_ADMIN_HOST_PORT must be set there or exported.
# Boot time = `docker compose up` of ket (ClickHouse already healthy) until /_health/ready is 200.
set -euo pipefail
export MSYS_NO_PATHCONV=1 # Git Bash on Windows mangles /paths in docker exec args
cd "$(dirname "$0")"
n=${1:-10}
port=${KET_ADMIN_HOST_PORT:-$(sed -n 's/^KET_ADMIN_HOST_PORT=//p' .env | tail -1)}
port=${port:-9090}
boots=() rss=()
for i in $(seq "$n"); do
  docker compose down -v >/dev/null 2>&1
  docker compose up -d --wait clickhouse >/dev/null
  start=$(date +%s.%N)
  docker compose up -d ket >/dev/null
  until curl -fs "localhost:$port/_health/ready" >/dev/null; do sleep 0.1; done
  boots+=("$(awk -v s="$start" -v e="$(date +%s.%N)" 'BEGIN{printf "%.2f", e-s}')")
  sleep 30 # settle before sampling idle memory
  cid=$(docker compose ps -q ket)
  rss+=("$(docker exec "$cid" awk '/^anon /{printf "%.1f", $2/1048576}' /sys/fs/cgroup/memory.stat)") # cgroup v2 anon = container RSS
  echo "run $i: boot ${boots[-1]} s, idle RSS ${rss[-1]} MB"
done
docker compose down -v >/dev/null 2>&1
p99=$(printf '%s\n' "${boots[@]}" | sort -n | awk '{a[NR]=$1} END{i=int(0.99*NR); if (i<0.99*NR) i++; print a[i]}')
max=$(printf '%s\n' "${rss[@]}" | sort -n | tail -1)
echo "boot p99 $p99 s (budget 15), idle RSS max $max MB (budget 350)"
awk -v b="$p99" -v r="$max" 'BEGIN{exit !(b <= 15 && r <= 350)}' && echo PASS || { echo FAIL; exit 1; }
