<!-- ket: aliases=guides/self-hosting/binaries.md -->
# Single-file binaries (`ket-server`)

`ket-server` is the whole Ket release in one executable (Burrito 1.6.0), for one machine without Docker (plan 11
§11). Targets: `linux_x64`, `linux_arm64` (glibc), `macos_arm64`. It bundles the Erlang runtime, every NIF
(including DuckDB), the dashboard, workerd, esbuild, tsc and `ket-symbolizer`. It does not bundle ClickHouse or
Doris: with a binary, use DuckDB or point it at a database server.

Requirements: Linux with glibc 2.35 or newer (Debian 12, Ubuntu 22.04, RHEL 10 and later; RHEL 9 and its rebuilds have 2.34), `libssl3` and
`libstdc++6`; musl distributions (Alpine) are not supported. macOS on Apple silicon. Windows runs Ket through Docker.

## Getting one

The binaries are built by the manual workflow `.github/workflows/binaries.yml` (Actions → binaries → Run workflow;
input `ref`, default the ref the run starts on). Each target is built natively on its own runner and smoke-tested
(`version`, `doctor --offline`, `help`, a DuckDB self-test, a boot with `/_health/ready` and `analytics status`, a
linked-library check, and on Linux `version` in a `debian:12` container). Each run uploads
`ket-server-<version>-<target>.zip` with the binary, `LICENSE`, `NOTICE` and `SHA256SUMS` as workflow artifacts; no
release is published.

```sh
unzip ket-server-<version>-linux_x64.zip && cd ket-server-<version>-linux_x64
sha256sum -c SHA256SUMS            # macOS: shasum -a 256 -c SHA256SUMS
xattr -d com.apple.quarantine ./ket-server   # macOS only: the binary is unsigned
```

## First start

With none of `KET_APP_DB_URL`, `KET_ANALYTICS_DB` and `KET_CH_URL` set, `./ket-server` prints the smallest setup
and exits 1 (ClickHouse stays the default):

```sh
export KET_ANALYTICS_DB=duckdb
export KET_SECRET_KEY_BASE="$(openssl rand -base64 48)"   # keep it: sessions and signed tokens use it
./ket-server admin create you@example.com
./ket-server
```

Then open `http://localhost:8080`. For ClickHouse set `KET_CH_URL` instead of `KET_ANALYTICS_DB`.

## Defaults inside the binary

Every var below is filled only when unset or blank; any `KET_*` setting works as with the image.

| Var | Default |
|---|---|
| `KET_DATA_DIR` | Linux `$XDG_DATA_HOME/ket`, else `~/.local/share/ket`; macOS `~/Library/Application Support/Ket` (created 0700) |
| `KET_PUBLIC_URL` | `http://localhost:8080` |
| `KET_WORKERD_BIN`, `KET_ESBUILD_BIN`, `KET_TSC_BIN`, `KET_SYMBOLIZER_BIN` | the bundled copies in the unpacked payload |
| `KET_WORKERD_MODE`, `KET_SYMBOLIZER_MODE` | `nocgroup` on macOS or without a writable cgroup v2 subtree |

Under `KET_DATA_DIR` live `app.db`, `analytics.duckdb`, `wal/`, `objects/`, `geoip/`, `symcache/` and `COOKIE`.
GeoIP files are not bundled: the daily refresh job (04:17 UTC, with `KET_GEOIP_AUTO_UPDATE` on) downloads them on
its first run; `./ket-server rpc 'Oban.insert!(Ket.Ingest.Jobs.RefreshGeoIP.new(%{}))'` fetches them at once.

## Commands

The binary runs every [`ket` command](cli.md): `./ket-server migrate …`, `./ket-server doctor`,
`./ket-server analytics freeze`. Without arguments (or with `start`) it starts the server.

| Command | What it does |
|---|---|
| `eval EXPR` | evaluates an Elixir expression locally |
| `rpc EXPR` | evaluates it on the running server |
| `remote` | an IEx shell attached to the running server |
| `stop`, `restart`, `pid` | sent to the running server |
| `start_iex`, `daemon`, `daemon_iex` | exit 2: run the binary under systemd or launchd instead |

The server starts Erlang distribution on loopback only, as node `ket@127.0.0.1` (`RELEASE_NODE` overrides, and
`RELEASE_DISTRIBUTION=sname` switches to short names). The cookie is `KET_ERLANG_COOKIE`, else
`<KET_DATA_DIR>/COOKIE` (random, mode 0600, created on first start). Commands read the same cookie, so run them as
the same user with the same `KET_DATA_DIR`.
