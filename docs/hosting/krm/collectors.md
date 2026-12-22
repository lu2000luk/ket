# Processes, containers, GPUs and services

What the resource monitor agent (`krm`) measures beyond CPU, memory, disks and network, how to configure it, and which
permission each part needs. Every collector here is on by default, except process watches, which start with the first
watch you add. A collector that finds nothing to measure (no GPU, no battery, no Docker) reports `unavailable` with the
reason and sends nothing.

| Collector | Measures | Every | Systems |
|---|---|---|---|
| `processes` | the processes using most CPU and most memory, process counts by state | 15 s | all |
| `process_watch` | the processes you name: found or not, restarts, CPU, memory, open files, IO | 15 s | all |
| `containers` | Docker, Podman and containerd containers | 10 s | all (containerd: Linux) |
| `gpu` | NVIDIA, AMD and Apple GPUs | 10 s | Linux, Windows, macOS |
| `battery` | charge, state, health, cycles, time left | 60 s | all |
| `systemd` | unit states, restarts, failed units | 60 s | Linux |
| `windows_services` | service states, services that should run and do not | 60 s | Windows |
| `tcp` | connections by state and port, retransmits, listen drops | 30 s | all |

Metric names, units and labels are in the catalog: `krm catalog` on the machine, or
[`krm_metrics.catalog`](../../reference/api/monitors/krm_metrics.catalog.md). To see what a machine would send, without
sending it:

```sh
krm test --collector containers
```

## Change the configuration

Edit the node's **Config** tab, a profile, or the API. The examples below are values for `patch`:

```sh
curl -X PATCH "$KET_URL/api/v1/environments/$ENV_ID/krm-monitors/web-1/config" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"patch": {"collectors": {"processes": {"top_n": 20}}}, "summary": "more processes"}'
```

Every collector takes `enabled`, `interval`, `filters` and per-metric settings. A filter entry is a glob, or a regex
written `/…/`; `exclude` wins over `include`.

`max_items` is the most things a collector reports after its filters (1 to 10000). The collector's status says how many
were left out:

| Collector | `max_items` counts | Default |
|---|---|---|
| `containers`, `systemd` | containers, units | 500 |
| `windows_services` | services | 512 |
| `disk`, `temperature` | mounts and devices, sensors | 256 |
| `process_watch` | processes of one `each` watch | 100 |
| `network`, `gpu` | interfaces, GPUs | 64 |

More series also need room under the monitor's `max_series` (20000).

## Processes

`top_n` (10, at most 100) processes by CPU and `top_n` by memory, as one list. A process is reported from its second
appearance, so processes that live for seconds do not fill the series cap.

```json
{"collectors": {"processes": {
  "top_n": 20,
  "filters": {"users": {"exclude": ["root"]}, "processes": {"exclude": ["krm", "chrome*"]}}
}}}
```

Filters: `processes` (name), `exes` (path), `cmdlines` (whole command line) and `users`. `processes` excludes KRM itself
by default; setting `exclude` replaces that list.

**CPU share.** `process.cpu.utilization` is a share of the whole machine: 0.25 on 8 CPUs is two busy CPUs.

**Command lines.** KRM does not send command lines, because they often hold passwords. `cmdline` changes that:

| `cmdline` | `process.info` carries |
|---|---|
| `off` (default) | the executable path only |
| `redacted` | the command line, with values after `=`, password-like flags, `user:password@`, authorization headers and long random strings (also inside URLs and tokens) replaced by `***` |
| `full` | the command line as it is |

`redacted` is a best effort: a secret passed as a plain word (`app hunter2`) stays readable. Command lines are cut at 512
characters. Changing `cmdline` is recorded in the audit log like every config change.

## Watch a process

A watch follows named processes and reports `krm.watch.up`: 1 while at least one process matches, 0 when none does.

```json
{"collectors": {"process_watch": {"watches": [
  {"name": "postgres", "match": {"systemd_unit": "postgresql"}, "alert_if_absent": true},
  {"name": "api", "match": {"exe": "/usr/local/bin/node", "cmdline": "*server.js*"}, "aggregate": "each"},
  {"name": "worker", "match": {"container": "worker"}},
  {"name": "sshd", "match": {"pidfile": "/run/sshd.pid"}}
]}}}
```

Every matcher that is set must match:

| Matcher | Matches |
|---|---|
| `exe` | the executable path or its file name |
| `name` | the process name |
| `cmdline` | the whole command line (read on the machine, never sent) |
| `user` | the owner |
| `pidfile` | the process whose id the file holds |
| `systemd_unit` | processes of the unit (Linux; `.service` may be left out) |
| `container` | processes in the container (Linux; needs the `containers` collector) |

- `aggregate: "sum"` (default) adds the matching processes into one series per metric; `"each"` keeps one per process, at
  most `max_items` (100) per watch.
- `krm.watch.restarts` counts a matching process that ended and was replaced by a new one.
- The list replaces the one of the level below: a node with its own `watches` does not inherit the profile's.

**Alert when it is gone.** Set `alert_if_absent` on the watch and turn on the rule **Watched process down** (Alerts, shipped
disabled). It opens an incident per node and watch after 2 minutes without a match. For another condition write your own
[`krm.metric` rule](../../admin/alerts.md), for example restarts:

```json
{"name": "API restarting", "metric": "krm.metric", "aggregation": "increase", "op": ">", "threshold": 3, "window_s": 600,
 "filters": {"metric": "krm.watch.restarts", "watch": "api"}, "group_by": ["monitor"]}
```

Ket's own nodes watch `beam.smp`, `workerd` and `ket-symbolizer` through the built-in profile `ket-self`. A `ket-self`
profile created before this version keeps its config; add the watches there if you want them.

## Containers

KRM looks for Docker and Podman at their usual sockets (rootless ones and Docker Desktop included) and for containerd in
its state directory (also k3s and MicroK8s). Name the endpoints yourself when they are elsewhere:

```json
{"collectors": {"containers": {
  "sockets": ["unix:///srv/docker.sock"],
  "labels": ["com.docker.compose.project"],
  "filters": {"images": {"exclude": ["*/pause:*"]}, "labels": {"include": ["com.example.monitor=yes"]}}
}}}
```

- `sockets`: `unix:///path`, `npipe://name` (Windows) or `http://host:port`. KRM only reads (list, inspect, stats).
- `labels`: container labels to add to the series as `container.label.<key>`. Keep it to labels with few values.
- Filters: `containers` (name), `images`, and `labels` (written `key=value`).
- At most `max_items` (500) containers are reported, running ones first.
- Engines are asked at the same time. One that does not answer, or answers more than KRM accepts (16 MiB for the list), is
  named in the collector's status and the others are still reported. Rootless sockets belong to their users: set `sockets`
  to read only the ones you trust.
- `container.memory.usage` leaves out page cache the kernel can drop, as `docker stats` does.
- `container.cpu.utilization` is the share of the container's CPU limit, or of the machine without a limit.
- `krm.container.state` is 1 for the state a container is in (`running`, `exited`, …).
- `container.healthy` exists only for containers with a health check.
- Kubernetes containers carry `k8s.pod.name` and `k8s.namespace.name`.
- containerd needs cgroup v2 and has no restart count of its own: KRM counts a new container under the same name, from
  its own start.

## GPUs

| GPU | Source | Needs |
|---|---|---|
| NVIDIA, Linux | the driver's NVML library | the `krm-<version>-linux-<arch>-gpu` build: the normal one is static and cannot load the library |
| NVIDIA, Windows | the driver's NVML library | the normal build |
| AMD, Linux | the `amdgpu` driver's `/sys` files | any build |
| Apple | the GPU statistics of macOS | utilization and memory in use only |

NVIDIA cards also report GPU memory per process (`krm.gpu.process.memory.usage`, at most `max_processes` per GPU: 50),
except on Windows, where the driver does not tell. A card that stops answering is named in the status and the others are
still reported. In a container start KRM with the NVIDIA container runtime (`--gpus all`).

## Services and connections

- **systemd**: `*.service` units by default. `{"filters": {"units": {"include": ["*.service", "*.timer"]}}}` adds timers.
  KRM in a container cannot ask the host's systemd; install it as a service there.
- **Windows services**: `krm.windows.service.up` is 0 for a service that starts with Windows and is not running. Some
  such services stop on purpose once their work is done; filter them out before alerting.
- **TCP**: `{"collectors": {"tcp": {"ports": [443, 5432]}}}` also counts connections per local port and state (up to 1024 ports).

## Permissions

KRM runs as its own user, `krm`. What that user may not read is left out, the rest is still sent, and the collector's
status is `permission_denied` with the command that grants it:

| To read | Linux | Windows |
|---|---|---|
| open files and IO of other users' processes | `krm service install --cap CAP_SYS_PTRACE --cap CAP_DAC_READ_SEARCH` | `--run-as LocalSystem` |
| Docker | `krm service install --group docker` | add the account to `docker-users` |
| rootful Podman | `krm service install --run-as root` | |
| containerd | `krm service install --cap CAP_DAC_READ_SEARCH` or `--run-as root` | |

Access to the Docker socket is as good as root on that machine. On macOS KRM runs as root already.
