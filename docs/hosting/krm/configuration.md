# Connect and configure KRM

The agent needs three facts to start: a name, an address and a token. They live in `krm.toml` on the machine. What it
measures and how often comes from Ket, so you change a fleet from one place and never edit files on servers.

## krm.toml

`krm service install` writes this file ([where](install.md#files)):

```toml
name = "web-1"
endpoint = "https://ket.example.com"
token_file = "/var/lib/krm/token"
```

| Key | Default | |
|---|---|---|
| `name` | the host name | the monitor's name |
| `endpoint` | none | `https://…`, or `unix://…` and `pipe://…` for a Ket on the same machine. Without one KRM runs [without Ket](#without-ket) |
| `token`, `token_file` | none | the monitor's token or an enrollment key; set one of the two |
| `ca_file` | none | a PEM file with your own certificate authority, added to the ones the system trusts |
| `proxy` | none | an HTTP proxy for the connection to Ket |
| `buffer_dir` | the state directory | where the offline buffer lives |
| `host_root` | none | where the host's `/` is mounted, in a container |
| `allow_insecure` | `false` | allows `http://`: the token then travels in the clear |
| `[overrides]` | none | [local settings](#local-overrides) |
| `[standalone]` | none | the whole configuration, when there is no endpoint |

Every top-level key also reads from an environment variable, which wins: `KRM_NAME`, `KRM_ENDPOINT`, `KRM_TOKEN`,
`KRM_HOST_ROOT`. Unknown keys are errors. Check a file with `krm config validate`, then `krm service restart`.

## Profiles and overrides

The configuration a monitor runs with is built in layers. A later layer wins, key by key:

1. the built-in defaults
2. the environment's defaults ([`krm_settings.update`](../../reference/api/monitors/krm_settings.update.md))
3. the monitor's **profiles**, in order: named sets of settings shared by many monitors, such as `web` or `database`
4. the monitor's own settings
5. `[overrides]` in `krm.toml`, for keys you did not lock

Edit them under **Nodes**, or through the API:

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/krm-profiles" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"name": "database", "config": {"flush_interval": "5s", "collectors": {"processes": {"top_n": 20}}}}'

curl -X PATCH "$KET_URL/api/v1/environments/$ENV_ID/krm-monitors/web-1/config" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"patch": {"collectors": {"cpu": {"interval": "5s"}}}, "summary": "finer CPU"}'
```

In a patch, `null` removes a key, which returns it to the layer below. [KRM configuration](../../reference/krm-config.md)
lists every key.

A change is checked before it is stored and reaches a connected agent in about a second, without a restart. Every
change is a version: the **Config** tab shows its difference and rolls back. When an agent rejects a version it keeps
the last good one, and the node shows **Degraded** with the reason.

### Local overrides

Someone with access to the machine can set keys there:

```toml
[overrides]
"collectors.disk.interval" = "30s"
"collectors.processes.enabled" = false
```

An override applies only where Ket leaves the default. To forbid them, set `lock` in Ket: `"all"`, or a list of keys
such as `["retention", "transport"]`. The **Config** tab lists the overrides an agent ignored.

## Tokens

A token (`ket_krm_…`) works for one monitor and can send data and read that monitor's configuration, nothing else. It
can have scopes, an expiry and IP ranges.

- **Rotate**: **Token → Rotate** creates a new token. The old ones work for 24 hours more (at most 30 days through
  [`krm_monitors.rotate_token`](../../reference/api/monitors/krm_monitors.rotate_token.md)). Write the new one to the
  token file; the agent reads the file again on its own when Ket refuses the old token.
- **Revoke**: stops a token at once. The agent keeps measuring into its buffer until it gets a new one.

A second machine that uses the same token still works, but the two share one monitor and their numbers mix;
`machine_changed_at` of [`krm_monitors.get`](../../reference/api/monitors/krm_monitors.get.md) is when that was last seen.

## How data is sent

KRM sends a compressed batch every `flush_interval` (10 s) over HTTPS to the endpoint. It opens every connection
itself, so nothing on the machine listens and no inbound firewall rule is needed.

| Ket or a proxy answers | The agent |
|---|---|
| `401`, `403` | stops sending, keeps measuring into the buffer, and reads the token file again every 30 s |
| `408`, `425`, `429`, `5xx`, no answer | waits 1 s, doubling to 60 s, or as long as `Retry-After` says (at most 10 minutes) |
| `413` | sends half the batch |
| `426` | pauses 10 minutes: agent and Ket are too many versions apart |

A clock that is off by a second or more is corrected in the stored times.

### Offline buffer

While Ket cannot be reached, batches go to a buffer on disk and are sent in order afterwards. A resent batch is never
stored twice.

| Key under `buffer` | Default | |
|---|---|---|
| `max_bytes` | 512 MiB | the most disk it uses |
| `policy` | `drop_oldest` | when full: `drop_oldest`, `drop_newest`, or `block` (stop measuring) |
| `resend_rate` | `4` | how much faster than live it catches up |
| `live_first` | `false` | send new data before the backlog |

`krm buffer stats` shows what waits and `krm buffer clear` deletes it, both while the agent is stopped. Lost batches
appear as a gap in charts, not as a line drawn through it.

### Send as OpenTelemetry

`transport.mode` set to `otlp` sends the same metrics and logs as OTLP. Without an endpoint they still go to Ket; with
one they go to any OpenTelemetry backend, and Ket keeps managing the configuration:

```sh
curl -X PATCH "$KET_URL/api/v1/environments/$ENV_ID/krm-monitors/web-1/config" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"patch": {"transport": {"mode": "otlp", "otlp": {
        "endpoint": "https://otel.example.com:4318", "protocol": "http/protobuf",
        "headers": {"authorization": "vault:otel_auth"}}}}}'
```

`protocol` is `http/protobuf`, `http/json` or `grpc`, and `temporality` is `cumulative` or `delta`. A header value
`vault:<name>` is replaced by that secret of the environment; adding one needs `secrets:reveal`. A monitor
sends to one place: metrics that go elsewhere are not on the Nodes page.

### Without Ket

Without an `endpoint` the agent takes its whole configuration from `[standalone]` and sends OTLP to the endpoint named
there:

```toml
name = "edge-7"

[standalone]
flush_interval = "15s"

[standalone.transport]
mode = "otlp"

[standalone.transport.otlp]
endpoint = "https://otel.example.com:4318"
```

## Retention and size

Raw points are kept 3 days, 1-minute values 30 days, 1-hour values 400 days and daily values 5 years. Set `retention`
per environment, profile or monitor, and per metric under `retention.metrics`. Charts read the level that fits their
range, so old ranges stay fast.

A monitor sends at most `max_series` series (20 000) and an environment stores at most `max_series_per_env`; what is
beyond is dropped and counted in `krm.series.dropped`. Fewer labels are the cure: `drop_labels`, per metric or for
all.
