# Custom collection

KRM can run your commands, scrape metric endpoints, check services, tail logs and take OpenTelemetry data from the
apps on its machine. All of it is configured in Ket like the rest of a monitor's config: in `collectors` of the env
defaults, a profile or the monitor's overrides (`krm_settings.update`, `krm_profiles.update`, `krm_config.update`), or
in `[standalone]` of `krm.toml` for an agent without Ket. A collector runs once it has an item; `otlp_local` also needs
`enabled: true`.

Try a config on the machine before you rely on it:

```sh
krm test --effective            # everything Ket sends this monitor, run once, points and errors printed
krm test --collector checks --effective
```

Lists (`commands`, `targets`, `checks`, `files`) are replaced as a whole by the next config level, not joined: a
monitor whose overrides set `checks` does not also run the checks of its profile.

## Secrets

Passwords, tokens and headers belong in **Settings > Secrets**, not in the config. A value that is only
`vault:<name>` is replaced by that secret's value for the monitor's environment when Ket sends the config to the
agent; labels are stored in the clear, so nothing in them is replaced. The stored config, its history, the audit log
and the dashboard keep the reference. After you rotate a secret, the agent gets the new value within seconds. While a
secret has no value, only the command, target or check that uses it fails, with the name of the missing secret as its
error; an OTLP header without a value makes the agent reject the version and keep the last good one.

Whoever writes such a reference decides where the secret goes. Adding one, or changing the address or command of a
target that has one, therefore needs the permission `secrets:reveal` besides `monitors:write`, in a monitor's config, a
profile and the environment's defaults alike, and a model can never do it. Everything else about such a target
(interval, timeout, labels) needs only `monitors:write`.

Whoever holds a monitor's token can read the secrets in its config too. Minting or rotating a token for a monitor whose
config has a reference, and creating an enrollment key whose profiles, environment defaults or pending monitors have
one, therefore also needs `secrets:reveal`.

## Commands (`exec`)

```json
{
  "collectors": {
    "exec": {
      "commands": [
        {
          "name": "mail-queue",
          "command": ["/usr/local/bin/queue-stats", "--json"],
          "interval": "30s",
          "timeout": "5s",
          "parse": "json",
          "json_paths": { "mail.queue.depth": "$.queues[*].depth", "mail.queue.oldest": "$.oldest_s" },
          "env": { "API_TOKEN": "vault:mailToken" },
          "labels": { "team": "mail" }
        },
        { "name": "disk", "command": ["/usr/lib/nagios/plugins/check_disk", "-w", "10%", "/"], "parse": "nagios" }
      ]
    }
  }
}
```

A command is a program and its arguments. There is no shell, so pipes, globs and `$VARS` do nothing; when you need
them, write `["sh", "-c", "df -P / | tail -1"]`. Ket never sends a command that is not in the config.

| `parse` | Stdout | Metrics |
|---|---|---|
| `number` (default) | one number | `metric` (default `krm.exec.value`), with `unit` and `kind` (`gauge` or `counter`) |
| `json` | a JSON document | one per entry of `json_paths`; `[*]` gives one series per element with the label `index` |
| `prometheus` | Prometheus or OpenMetrics text | the samples as printed |
| `nagios` | a Nagios or Monitoring Plugins check | `krm.exec.state` (0 to 3) and its performance data as `nagios.<label>`, in seconds, bytes and ratios |

Every command also writes `krm.exec.up`, `krm.exec.exit_code` and `krm.exec.duration` with the label `exec` (its name).
A non-zero exit, a timeout, unreadable output or more than `max_output_bytes` (1 MiB) on stdout makes `krm.exec.up` 0,
and the reason with the first KiB of stderr is in the monitor's status. For `nagios`, exits 0, 1 and 2 are states and
not failures. At the timeout KRM kills the command and everything it started.

A command gets KRM's environment without the `KRM_*` variables, plus `env`. It runs as KRM's user. `run_as` picks
another Unix user, which needs a KRM that runs as root (`krm service install --run-as root`). Running a command as
root needs `allow_root: true`, also when KRM itself is root and `run_as` is absent.

## Metric endpoints (`scrape`)

```json
{
  "collectors": {
    "scrape": {
      "targets": [
        {
          "name": "node",
          "url": "http://127.0.0.1:9100/metrics",
          "metric_relabel": [{ "source_labels": ["__name__"], "regex": "go_.*", "action": "drop" }]
        },
        {
          "name": "billing",
          "url": "https://billing.internal/metrics",
          "auth": { "bearer": "vault:billingMetrics" },
          "tls": { "ca_file": "/etc/ssl/internal-ca.pem" },
          "interval": "15s"
        }
      ]
    }
  }
}
```

`format` is `auto` (from the content type), `prometheus`, `openmetrics` or `json` with `json_paths`. Samples keep
their names, so `rate(http_requests_total[5m])` works in PromQL as it does in Prometheus. Each series gets
`scrape.target` and `scrape.url` (without query and credentials) and the monitor's labels. When a scraped label has
the same name, the scraped one becomes `exported_<label>`; `honor_labels: true` keeps the scraped one instead, except
for `monitor` and `host.name`.

`metric_relabel` rules work as Prometheus' `metric_relabel_configs` with the actions `keep`, `drop` and `replace`.
A redirect is followed only within the same scheme, host and port, so credentials never reach another server.
Past `max_series` samples (10000) the rest is cut and reported. A sample's time is the scrape's: timestamps in the
exposition are not used. `krm.scrape.up`, `krm.scrape.duration` and `krm.scrape.samples` describe each target.

## Checks (`checks`)

```json
{
  "collectors": {
    "checks": {
      "checks": [
        { "name": "site", "kind": "http", "url": "https://example.com/health", "expect_body": "ok" },
        { "name": "smtp", "kind": "tcp", "host": "mail.internal", "port": 25, "expect": "220" },
        { "name": "gateway", "kind": "ping", "host": "10.0.0.1", "interval": "10s" },
        { "name": "zone", "kind": "dns", "host": "example.com", "type": "MX", "server": "1.1.1.1" },
        { "name": "cert", "kind": "tls", "host": "example.com" }
      ]
    }
  }
}
```

Checks run on the monitor's machine, so they see what it sees: internal services, private DNS.

| Kind | Options | Metrics besides `krm.check.up` and `krm.check.duration` |
|---|---|---|
| `http` | `url`, `method`, `headers`, `body`, `expect_status` (`200-399`), `expect_body`, `follow_redirects`, `tls_skip_verify`, `ca_file` | `krm.check.status_code`, the DNS, connect, TLS and first byte durations, and the certificate metrics on https |
| `tcp` | `host`, `port`, `send`, `expect` | `krm.check.connect.duration` |
| `ping` | `host`, `count` (3) | `krm.check.ping.rtt.min`, `.avg`, `.max`, `krm.check.ping.loss` |
| `dns` | `host` (the name), `type` (A), `server`, `expect` | `krm.check.dns.duration`, `krm.check.dns.answers` |
| `tls` | `host`, `port` (443), `sni`, `tls_skip_verify`, `ca_file` | `krm.check.tls.days_left` (label `issuer`), `krm.check.tls.valid` |

`expect` and `expect_body` are text to find, or a regex written `/…/`. `krm.check.up` turns 0 after `fail_after`
failures in a row (2) and 1 after one success. An expired or untrusted certificate is a failure;
`krm.check.tls.days_left` is still reported, so alert on it before it reaches 0.

The monitor shows every check with its last error, `krm.checkChanged` hooks fire when one changes, and alert rules use
`krm.check`. A failing check does not make the monitor `degraded`: the agent did its work.

Ping needs an ICMP socket. On Linux, allow it for every user with
`sysctl -w net.ipv4.ping_group_range="0 2147483647"` or give KRM the capability with
`krm service install --cap CAP_NET_RAW`. On Windows, ping works over IPv4 only; use a `tcp` check for an IPv6 host.

## Logs (`logs`)

```json
{
  "collectors": {
    "logs": {
      "files": [
        {
          "name": "shop",
          "paths": ["/var/log/shop/*.log"],
          "multiline": { "start_pattern": "^\\d{4}-" },
          "parse": "regex",
          "regex": "^(?P<time>\\S+) (?P<level>\\w+) (?P<message>(?s:.*))$",
          "exclude": ["GET /health"],
          "service": "shop"
        }
      ],
      "journald": { "units": ["nginx.service"], "priority_max": 4 },
      "windows": { "channels": ["System", "Application"], "xpath": "*[System[Level<=3]]" }
    }
  }
}
```

Records land in Ket's logs with source `krm`, the resource attributes `host.name`, `ket.krm.monitor` and
`service.name` (`krm`, or the file's `service`), the static labels, and the attributes `krm.log` (the source's name)
and `log.file.path`, `journald.unit` or `winlog.channel`. They wait in the disk buffer while Ket is away and pass the
environment's PII policy like any other log. The agent's token needs the scope `logs`.

**Files.** `paths` takes globs; compressed files are skipped. The first time KRM sees a file it starts at its end
(`start: "beginning"` reads all of it); a file that appears later is read whole. Positions are saved in the buffer
directory, so a restart goes on where it stopped. Both kinds of rotation are followed: a renamed file is read to its
end for `rotate_wait` (30s) more, and a file that was copied and truncated is read again from the start. With
copytruncate, lines written between the copy and the truncation are lost; that is how copytruncate works. KRM looks at
the files every `poll_interval` (1s), which also works on network and container filesystems.

- `multiline.start_pattern` matches the first line of a record; the lines after it are joined to it, up to
  `max_lines` (500) or until nothing came for `timeout`.
- `parse` reads `json`, `logfmt` or a `regex` with named groups. Well-known fields become the record's message, level,
  time and trace context; the rest are attributes. `severity_from` names the level's field, or is a regex `/…/` that
  finds the level in the line. A line that does not parse is kept as it is.
- `include` keeps the lines that match one of its regexes, then `exclude` drops the ones that match.
- `max_line_bytes` (16 KiB) cuts longer lines and marks them `krm.log.truncated`; `rate_limit` (1000 lines per second)
  slows reading down. Nothing is dropped: `krm.logs.lag` shows how many bytes KRM is behind.

KRM's user must be able to read the files: `krm service install --group adm` covers `/var/log` on Debian and Ubuntu.

**journald.** KRM runs `journalctl --follow` and maps the priority to the severity. Filters that are set must all match;
`matches` takes `FIELD=value`. KRM's user needs the group: `krm service install --group systemd-journal`.

**Windows Event Log.** `channels` are the names `wevtutil el` lists. The Security channel needs a KRM that runs as
LocalSystem or a member of Event Log Readers.

## OpenTelemetry from local apps (`otlp_local`)

```json
{ "collectors": { "otlp_local": { "enabled": true, "grpc": "127.0.0.1:4317" } } }
```

KRM then listens on `127.0.0.1:4318` (OTLP/HTTP, protobuf or JSON) and, when `grpc` is set, for OTLP/gRPC. Point an
app at it and give it nothing else, not even a key:

```sh
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
```

Metrics, logs and traces get `ket.krm.monitor`, and `host.name` and the static labels where they are missing. They wait
in the disk buffer while Ket is away and then go where KRM's own data goes: to Ket, or in OTLP mode to the configured
collector. In Ket they are ordinary [OpenTelemetry data](../../guides/opentelemetry.md) of the environment: traces and
metrics in their explorers, logs with source `krm`. The monitor's token needs the scope `logs` for logs, and the scope
`otlp` when KRM itself is in OTLP mode.

The receiver has no authentication: whoever reaches the port can write telemetry as this monitor. Keep it on loopback;
for containers on the same machine use the bridge's address (`"http": "172.17.0.1:4318"`), not `0.0.0.0`, unless a
firewall covers it. `"http": "off"` leaves only gRPC. A request over `max_body_bytes` (4 MiB) gets `413`, and
when KRM has no room it answers `503` with `Retry-After`, which SDKs retry.

## Limits

| | |
|---|---|
| Items | 100 commands, 100 scrape targets, 200 checks, 50 file entries |
| Interval of an item | 1s to 1h; its timeout is at most the interval |
| Series | they count toward the monitor's `max_series` |
| Labels of an item | 32, values up to 256 bytes |

`krm_config.schema` returns the JSON Schema with every option and its default.
