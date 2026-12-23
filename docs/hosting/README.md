<!-- ket: aliases=guides/self-hosting/README.md -->
# Hosting

Concepts:

- [How Ket runs](how-ket-runs.md): one image, roles, the two listeners, where data lives, one node or a cluster
- [Configuration](configuration.md): env vars, secrets in files, settings stored in the instance, checking the
  result
- [Choosing an analytics backend](analytics-backends.md): ClickHouse, DuckDB (the whole system in one container),
  Apache Doris
- [The docs site and `/docs`](docs.md): raw markdown by default, the `ket-docs` container next to Ket, the `[docs]`
  table, public deploys, the agent's docs

Install:

- [Running the Docker image](docker.md): the compose stack, running without Compose, `ket` commands, secrets in
  files
- [Installing with `ket-setup`](setup-cli.md): interactive and unattended installs, upgrade, status, uninstall
- [Single-file binaries (`ket-server`)](binaries.md): Linux x64/arm64 and macOS arm64, no Docker
- [Kubernetes and rolling upgrades](kubernetes.md): the Helm chart, draining on SIGTERM, version skew
- [Running Ket on Railway](railway.md): deploying, connect and tokens, metrics, edge data and tracing, clustering,
  regions, scaling and autoscaling, recommended settings, limits, preview APIs
- [Running behind a reverse proxy or CDN](reverse-proxy.md): trusted proxies, CDN presets, geo headers, `whoami`

Operate:

- [Upgrading Ket](upgrades.md): backups first, pending migrations, each install type, going back
- [Operating Ket](operations.md): health, metrics, role restarts, instance settings, WAL recovery, keys
- [Backups and restore](backups.md): plans, S3/R2/Hugging Face destinations, encryption and lost keys, retention,
  verification, restore (API, `ket backup`, `ket-setup restore`), maintenance mode
- [Moving data with `ket migrate`](migrate.md): between SQLite, Turso and Postgres, or ClickHouse, DuckDB and Doris
- [Script resource limits](script-limits.md): cgroup limits for workerd and the crash symbolizer
- [Processes, containers, GPUs and services](krm/collectors.md): what the `krm` agent measures, process watches,
  command lines, permissions
- [Custom collection](krm/custom-collection.md): commands, Prometheus scrapes, HTTP, TCP, ping, DNS and TLS checks,
  log files, journald, Windows events and a local OTLP receiver on a monitored machine
- [Language runtimes](krm/runtimes.md): JVM, Node.js, Python, Go, .NET, BEAM, Ruby and PHP-FPM metrics from the
  resource monitor agent
- [Platform monitors](krm/platform-monitors.md): Railway services and replicas and Cloudflare Workers as resource monitors,
  states, metric names
- [Profiling a node and deciding native offloads](profiling.md): harnesses, flame graphs, call counts

Reference:

- [The `ket` command](cli.md): `doctor`, `schema`, `secrets`, `admin`, `analytics freeze`, and running commands in
  Docker
- [Environment variables](../reference/env-vars.md): every setting with its type and default
- [`bill.toml` reference](../reference/bill-toml.md): the install file `ket-setup` writes and reads
- [`.ketbak` format](../reference/backup-format.md): the backup file at byte level, with the version rules

When something goes wrong: [Troubleshooting](troubleshooting.md).
