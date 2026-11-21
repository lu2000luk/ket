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

# Benchee scripts in server/bench
bench:
    cd server && ls bench/*.exs 2>/dev/null | xargs -r -n1 mix run

# Same checks as the CI lint jobs
lint:
    cd server && mix format --check-formatted
    cd server && mix compile --warnings-as-errors
    cd server && mix credo --strict
    cd server && mix sobelow --config
    cd server && mix deps.audit --ignore-file .mix-audit-skips
    pnpm lint
    pnpm turbo run typecheck

# Web bundle + prod OTP release (the Docker image wraps this)
release:
    pnpm --filter web build
    cd server && MIX_ENV=prod mix release --overwrite
