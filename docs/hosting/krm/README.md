# Monitoring machines with KRM

KRM (Ket Resource Monitor) is a small agent, one binary called `krm`, that measures a machine and sends the numbers to
Ket. It runs on Linux, macOS, Windows and FreeBSD, on servers, laptops, in Docker and on Kubernetes nodes. In Ket each
machine is a **monitor** on the **Nodes** page (`/nodes` in an environment).

Out of the box it measures CPU, memory, disks, network, temperatures, processes, containers, GPUs, system services
and connections. With configuration it also runs commands, scrapes Prometheus endpoints, checks services, tails logs
and reads language runtimes.

Set it up:

- [Install KRM](install.md): Linux, macOS, Windows, FreeBSD, Docker, Kubernetes, fleets, upgrading, uninstalling
- [Connect and configure KRM](configuration.md): `krm.toml`, tokens, profiles and overrides, sending as OTLP, the
  offline buffer, running without Ket
- [Monitor the machine Ket runs on](self-monitor.md): one switch for instance admins, with Ket's own internals

Choose what it measures:

- [Processes, containers, GPUs and services](collectors.md): the built-in collectors, process watches, command lines,
  permissions
- [Custom collection](custom-collection.md): commands, Prometheus scrapes, HTTP, TCP, ping, DNS and TLS checks, log
  files, journald, Windows events and a local OTLP receiver
- [Language runtimes](runtimes.md): JVM, Node.js, Python, Go, .NET, BEAM, Ruby and PHP-FPM
- [Platform monitors](platform-monitors.md): Railway services and Cloudflare Workers next to your machines, without an
  agent

When something is wrong: [KRM troubleshooting](troubleshooting.md).

Look things up:

- [KRM configuration](../../reference/krm-config.md): every key
- [KRM metrics](../../reference/krm-metrics.md): every metric with its unit, labels and default interval

## Use the numbers

| To | Use |
|---|---|
| See one machine | its page under **Nodes**: Overview, Processes, Containers, GPUs, Runtimes, Checks, Logs |
| Build boards | the **Fleet** and **Node overview** templates and live tiles: [Dashboards](../../guides/live-dashboards.md) |
| Get told | the seven KRM alert rules that ship disabled: [Alerts](../../admin/alerts.md#resource-monitor-krm-metrics) |
| Query with PromQL | Ket's Prometheus API, `job="krm"`: [Query APIs](../../guides/query-apis.md#prometheus) |
| Chart in Grafana | [Grafana](../../admin/integrations/grafana.md) |
| Read from a script | `utils.metrics`: [Script API](../../reference/scripts/metrics.md) |

The agent log lines arrive with your other logs, on the monitor's **Logs** tab.

## States

| State | Meaning |
|---|---|
| Pending | created, never connected |
| Online | reporting |
| Degraded | reporting, but a collector fails, batches drop, the clock is more than 30 s off or the config was rejected |
| Offline | nothing for three flush intervals (at least 60 s; change it with `offline_after`) |
| Disabled | switched off in Ket; its data is refused |
