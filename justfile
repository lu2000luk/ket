# Task entrypoints. Toolchain comes from mise.toml (`mise install`); run recipes inside it (`mise x -- just <recipe>`).

dev_deps := "docker compose -f deploy/compose/dev-deps.yml"

# Start Postgres + ClickHouse, then an IEx shell on the server
dev:
    {{dev_deps}} up -d --wait
    cd server && iex -S mix

# Windows (Git Bash): server in the dmix container on :18090, dashboard on Vite at http://localhost:5180
dev-win:
    scripts/dev-win up

# Fill the dev database with demo data: org/project/envs, owner login, keys, users, 30 days of events, flags,
# cohorts, insights (SEED_USERS=200 SEED_DAYS=30); re-run to add more users and events
dev-seed:
    scripts/dev-win seed

# What `dev-win` checks before it starts: tools, Docker, ports, disk, with the command that fixes each problem
dev-check:
    scripts/dev-win check

# dev-win helpers: remote IEx shell, server log, stop, wipe ket_dev
dev-iex:
    scripts/dev-win iex

dev-logs:
    scripts/dev-win logs

dev-stop:
    scripts/dev-win stop

dev-reset:
    scripts/dev-win reset

# The ket_funnel Doris UDAF jar into server/priv/doris/udf (needs a JDK, native/doris-udf/mise.toml); `just
# doris-udf golden` also runs its golden runner on the Elixir oracle's fixture (11 §7.6)
doris-udf *args:
    sh native/doris-udf/build.sh {{args}}

# Restore drill: back Ket up, destroy it, restore it into other databases, compare (13 §8.8); builds the image
backup-drill *args:
    node scripts/backup-drill/drill.mjs --build {{args}}

# Elixir and JS test suites
test:
    cd server && mix test
    pnpm turbo run test

# Benchee scripts in server/bench; `just bench native` runs the native offload harnesses in server/bench/native
# (01 §11.4, R-17: only when a developer asks; results go to docs/performance.md and 10-decisions)
bench suite="":
    cd server && if [ "{{suite}}" = native ]; then \
      for f in bench/native/*.exs; do MIX_ENV=test mix run --no-start "$f" || exit 1; done; \
    else ls bench/{{suite}}/*.exs 2>/dev/null | xargs -r -n1 mix run; fi

# Same checks as the CI lint jobs
lint:
    cd server && mix format --check-formatted
    cd server && mix compile --warnings-as-errors
    cd server && mix credo --strict
    cd server && mix sobelow --config
    cd server && mix deps.audit
    pnpm lint
    pnpm turbo run typecheck

# Helm chart: lint --strict, render three value sets and check them (helm pinned in deploy/helm/mise.toml)
helm-check:
    cd deploy/helm && mise install && mise x -- node check.mjs

# Web bundle + prod OTP release (the Docker image wraps this)
release:
    pnpm turbo run build --filter=web
    cd server && MIX_ENV=prod mix release --overwrite

# Hand-run live smoke of the AI proxy against real providers (04 §21; never in CI, OD-72). Needs a running Ket and
# KET_URL, KET_KEY, SMOKE_MODELS (see bench/ai-smoke/smoke.mjs)
ai-smoke:
    node bench/ai-smoke/smoke.mjs
