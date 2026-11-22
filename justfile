# Task entrypoints. Toolchain comes from mise.toml (`mise install`); run recipes inside it (`mise x -- just <recipe>`).

dev_deps := "docker compose -f deploy/compose/dev-deps.yml"

# Start Postgres + ClickHouse, then an IEx shell on the server
dev:
    {{dev_deps}} up -d --wait
    cd server && iex -S mix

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

# Web bundle + prod OTP release (the Docker image wraps this)
release:
    pnpm turbo run build --filter=web
    cd server && MIX_ENV=prod mix release --overwrite
