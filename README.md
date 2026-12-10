<p align="center">
  <img src="assets/banner.png" alt="Ket" width="100%">
</p>

<p align="center">
  Self-hosted analytics, crash reporting, feature flags, an AI gateway and marketing automation, in one server.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-black" alt="License: AGPL-3.0"></a>
  <img src="https://img.shields.io/badge/self--hosted-Docker-black" alt="Self-hosted with Docker">
  <img src="https://img.shields.io/badge/API-REST%20%C2%B7%20MCP-black" alt="REST and MCP">
</p>

## What you get

- **Product analytics:** events, funnels, retention, cohorts and SQL on ClickHouse, DuckDB or Apache Doris
- **Crash reporting:** web, mobile and server crashes with symbolication, releases and alerts
- **Feedback and surveys:** in-app widgets, surveys and imports from your form tools
- **Feature flags and experiments:** targeting, gradual rollouts and experiment stats
- **AI gateway:** one OpenAI-compatible endpoint for every provider, with routing, caching, budgets and evals
- **Marketing:** messaging, journeys, broadcasts, referrals, attribution and ad spend
- **Scripts and hooks:** versioned JavaScript that runs next to your data in self-hosted workerd
- **Privacy built in:** consent, data requests, retention and PII controls
- **Everything is an API:** every action is in REST, an MCP server and the built-in agent

A longer tour is in [docs/features.md](docs/features.md).

## Quick start

You need Docker with Compose.

**1. Get the compose file and its settings**

```sh
git clone https://github.com/lu2000luk/ket.git
cd ket/deploy/compose
cp .env.example .env
```

**2. Set the two required secrets in `.env`**

```sh
KET_SECRET_KEY_BASE=   # openssl rand -base64 64 | tr -d '\n'
KET_CH_PASSWORD=       # any password; values starting with change-me are rejected
```

**3. Start Ket**

```sh
docker compose up --build -d --wait
```

**4. Create your admin and sign in**

```sh
docker compose exec ket /opt/ket/bin/ket-entry admin create you@example.com
```

Open http://localhost:8080 and sign in. Health checks are on the admin port, which listens on loopback only: `curl http://127.0.0.1:9090/_health/ready`.

To stop Ket, run `docker compose down`. Your data is kept in Docker volumes.

## Next steps

| I want to… | Read |
|---|---|
| Install with an interactive installer instead | [Installing with `ket-setup`](docs/guides/self-hosting/setup-cli.md) |
| Run the image without Compose | [Running the Docker image](docs/guides/self-hosting/docker.md) |
| Run it as a single binary without Docker | [Single-file binaries](docs/guides/self-hosting/binaries.md) |
| Pick ClickHouse, DuckDB or Doris | [Analytics backends](docs/guides/self-hosting/analytics-backends.md) |
| Put Ket behind a proxy or CDN | [Reverse proxy and CDN](docs/guides/reverse-proxy.md) |
| Back up and restore | [Backups](docs/guides/self-hosting/backups.md) |
| Limit memory and CPU for scripts | [Script resource limits](docs/guides/self-hosting/script-limits.md) |
| Use the `ket` command | [The `ket` CLI](docs/guides/self-hosting/cli.md) |
| Connect Claude or another MCP client | [MCP](docs/guides/mcp.md) |
| Send OpenTelemetry data | [OpenTelemetry](docs/guides/opentelemetry.md) |
| Run it day to day | [Operating Ket](docs/guides/operations.md) |

Every setting is an environment variable, and [`deploy/compose/.env.example`](deploy/compose/.env.example) lists them all with their defaults.

## Documentation

- [Guides](docs/guides/README.md): setup, operations and every feature
- [Reference](docs/reference/README.md): hooks, webhook events, `bill.toml`, backup format
- [Architecture](docs/architecture.md): how the server is put together
- [Development](docs/development.md): building, testing and the repo layout
- [Plan and roadmap](docs/plan/00-overview.md)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

## License

AGPL-3.0. See [LICENSE](LICENSE).
