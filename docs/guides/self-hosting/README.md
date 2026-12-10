# Self-hosting Ket

Ket ships as the Docker image `ghcr.io/<owner>/ket` (the main distribution), as single-file binaries for one
machine without Docker, and with `ket-setup`, a host-side installer that builds a Docker install for you.

- [Choosing an analytics backend](analytics-backends.md): ClickHouse, DuckDB (the whole system in one container),
  Apache Doris (setup, and why it is tested by fakes)
- [Running the Docker image](docker.md): the compose stack, running without Compose, `ket` commands, secrets in files
- [Script resource limits](script-limits.md): cgroup limits for workerd and the crash symbolizer
- [Installing with `ket-setup`](setup-cli.md): interactive and unattended installs, upgrade, status, uninstall
- [`bill.toml` reference](../../reference/bill-toml.md): the install file `ket-setup` writes and reads
- [Single-file binaries (`ket-server`)](binaries.md): Linux x64/arm64 and macOS arm64
- [The `ket` command](cli.md): `doctor`, `schema`, `secrets`, `admin`, `analytics freeze`, and running commands in
  Docker
- [Moving data with `ket migrate`](migrate.md): between SQLite, Turso and Postgres, or ClickHouse, DuckDB and Doris
- [Backups and restore](backups.md): plans, S3/R2/Hugging Face destinations, encryption and lost keys, retention,
  verification, restore (API, `ket backup`, `ket-setup restore`), maintenance mode
- [`.ketbak` format](../../reference/backup-format.md): the backup file at byte level, with the version rules
- [Operating Ket](../operations.md): health, metrics, role restarts, WAL recovery
- [Profiling a node and deciding native offloads](profiling.md)

Every setting is an env var; `deploy/compose/.env.example` lists them all with their defaults.
