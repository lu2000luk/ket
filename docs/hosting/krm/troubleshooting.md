# KRM troubleshooting

Start with what the agent says. Its messages name the cause and the fix:

```sh
krm service status
journalctl -u krm -n 50          # Linux with systemd
tail -50 /Library/Logs/krm.log   # macOS
docker logs --tail 50 ket-krm    # Docker
krm config validate
```

## The node does not come online

| Message | Do |
|---|---|
| `could not connect` | nothing answers at `endpoint`: check the address, that Ket runs and that a firewall lets the machine out. Data is buffered meanwhile |
| `dns error` | the host name does not resolve on this machine |
| `certificate` | use the name in the certificate; for your own authority set `ca_file` |
| `plain http:// is refused` | use `https://`, or `allow_insecure = true` on a network you trust |
| `HTTP 401` | the token was revoked, replaced or has expired: create one on the **Token** tab and write it to the token file |
| `HTTP 403` | the monitor is disabled, the machine's address is outside the token's ranges, or the enrollment key does not allow this name |
| `HTTP 404` | the address is not a Ket server, or that Ket is older than the agent |
| `HTTP 413` | a proxy limits the request size: allow 4 MB or more |
| `HTTP 426` | update the older of the two |
| `HTTP 429` | raise `flush_interval` |

A buffer lock message means another `krm` runs with the same state directory. `Permission denied` on a command means it
needs `sudo`, or a terminal opened as Administrator.

## The install command from the Nodes page fails with 404

The commands under **Add node → Linux, macOS, Windows and FreeBSD** download the binary from your Ket, which this
version does not serve. Take the binary from the release instead and run the last line of the command:
[Install KRM](install.md#2-get-the-binary). The Docker and Kubernetes tabs are not affected.

## A collector is missing data

Look at **Details → Collectors** on the node, or run the collector once on the machine:

```sh
sudo -u krm krm test --collector containers
```

| State | Meaning |
|---|---|
| No permission | the `krm` user may not read it; the message holds the command that allows it. [Permissions](collectors.md#permissions) |
| Unavailable | nothing to measure: no GPU, no Docker, no battery |
| Slow | a run takes longer than its deadline: raise the collector's `interval` or `deadline` |
| Error | the message has the cause; the other collectors keep running |

`krm test` without `--effective` uses the defaults, and with it the configuration Ket sent.

## The numbers are the container's, not the host's

The container needs `--pid host`, `--network host`, `-v /:/host:ro` and `KRM_HOST_ROOT=/host`: [Docker](install.md#docker).
For Ket's own container see [Measure the host](self-monitor.md#measure-the-host-not-the-container).

## Charts have gaps

- The agent was off, or its buffer was full: `krm.buffer.dropped_batches` and the **Offline buffer** row on the node tell. Raise
  `buffer.max_bytes`.
- New series were dropped: `krm.series.dropped` grows. Drop labels or raise `max_series`.
- A setting made on the machine is ignored: Ket sets or locks that key. The **Config** tab lists it.

## Change a setting on many nodes at once

Put it in a [profile](configuration.md#profiles-and-overrides) instead of each node.
