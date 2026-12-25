# Monitor the machine Ket runs on

Ket can watch itself: an instance admin switches on the KRM that ships in the Ket image, with nothing to install and no
token. The node appears as `ket@<host name>` with the **Ket** tab, which charts Ket's own internals: schedulers, memory
and message queues of the runtime, app database connections, job queues, the analytics backend and the script workers.

Switch it on at `/admin` with **Install KRM on this node**, or:

```sh
curl -X POST "$KET_URL/api/v1/orgs/$ORG_ID/admin/krm/self/enable" \
  -H "Authorization: Bearer $KET_TOKEN" -H "Content-Type: application/json" -d '{}'
```

It needs `instance:admin`. Every Ket node with the `api` role reports as its own monitor, into the first production
environment unless you pass `env_id`. Pass `node` to change one node only.

The agent runs next to Ket under its supervision, limited to 64 MiB of memory and half a CPU core where the system
allows it, and talks to Ket over a local socket. It starts with the `ket-self` profile, which you can edit like any
other.

## Measure the host, not the container

In Docker the agent sees the Ket container: its limits, files and processes. To see the host, add the override file
that ships with the compose stack:

```sh
docker compose -f docker-compose.yml -f krm-host.yml up -d
```

It shares the host's process list with the Ket container and mounts the host's files read-only. Whoever takes over that
container can then read them, so use it on machines that only run Ket. The alternative is a normal
[KRM install](install.md) on the host. On Kubernetes use the [DaemonSet](install.md#kubernetes).

## States

| State | Meaning |
|---|---|
| Running | the agent reports |
| Restarting | it exited and starts again soon |
| Crashed | five exits in 10 minutes; it stays off until you switch it on again. The reason is on the page and in Ket's log |
| No binary | the image was built without KRM, or [`KET_KRM_BIN`](../../reference/env-vars.md#ket_krm_bin) points nowhere. Ket's internals are still reported |
| Error | no environment to write into, the monitor is disabled or the socket could not be opened; the reason is shown |

[`KET_KRM_SOCKET`](../../reference/env-vars.md#ket_krm_socket) moves the socket, for example when the data directory
cannot hold one. Switching the self-monitor off disables the monitor and keeps its data.
