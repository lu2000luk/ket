# Language runtimes

The resource monitor agent (`krm`) reads heap, garbage collection, threads and event loops of the JVM, Node.js, Python,
Go, .NET, BEAM, Ruby and PHP-FPM, mostly without a change to the application.

Every 60 seconds the agent lists the runtimes on the machine. They appear on the node's **Runtimes** tab under
**Detected**. Detection reads the process list and touches no process: the agent measures a runtime only after you add a
target for it. **Add watch** does that for one executable. A report holds about 500 runtimes: on a machine with more, the
list has at least one of every program, and the total below it.

| Runtime | Works without a change | Needs a change in the application |
|---|---|---|
| [JVM](#jvm) | heap, GC, threads, classes, safepoints, JIT | Jolokia or Prometheus endpoint |
| [Node.js](#nodejs) | with `--inspect` or an opt-in: heap, event loop utilization | prom-client endpoint: event loop delay, GC |
| [Python](#python) | thread count; with py-spy: active threads and GIL holders | `prometheus_client` endpoint: GC |
| [Go](#go) | CPU, memory, threads | `expvar` and `net/http/pprof`, or a client_golang endpoint |
| [.NET](#net) | GC, heap, thread pool, exceptions, locks | nothing |
| [BEAM](#beam-elixir-erlang-gleam) | with the node's cookie: schedulers, memory, processes, ETS | PromEx or another exporter |
| [Ruby](#ruby) | CPU, memory, threads | `prometheus_exporter` or Yabeda endpoint: GC, heap slots |
| [PHP-FPM](#php-fpm) | pool processes, queue, slow requests from the status page | OPcache through an exporter |

For every target the operating system gives CPU, resident memory, threads, open files and uptime of the process
(`krm.runtime.*`), whichever method reads the rest. Metrics over time from inside the application, with traces, are what
[OpenTelemetry](../../get-started/sdks/opentelemetry.md) sends; the two can run side by side.

## Add a target

Targets are the `runtimes` list of a node's configuration. Edit it on the **Config** tab, in a profile, or over the API:

```sh
curl -X PATCH "$KET_URL/api/v1/environments/$ENV_ID/krm-monitors/web-1/config" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"patch": {"runtimes": [
        {"name": "api", "runtime": "java", "match": {"exe": "java", "cmdline": "*api.jar*"}},
        {"name": "web", "runtime": "node", "endpoint": "http://127.0.0.1:3000/metrics"}
      ]}}'
```

`runtimes` is one value: a node that sets it does not add to its profile's list, it replaces it. **Add watch** copies the
profile's targets into the node and appends to them.

| Key | Meaning |
|---|---|
| `name` | the `target` label of the series, unique in the list |
| `runtime` | `java`, `node`, `python`, `go`, `dotnet`, `beam`, `ruby`, `php`; `bun`, `deno` and `other` get the process values only |
| `match` | which processes: `exe` (path or file name), `name`, `cmdline`, `user`, `pidfile`, `systemd_unit`, `container` (id or its start). All that are set must fit. Globs, or a regex as `/…/` |
| `pid` | one process, instead of `match` |
| `endpoint` | a URL to read; may be on another machine |
| `method` | one of the methods below; `auto` (default) takes the first that answers; `process` reads the operating system's values only |
| `interval`, `timeout` | how often (default 15 s) and how long one read may take (default 5 s, up to 1 min). A read that outlasts the interval delays only its own target |
| `service_name` | the `service.name` label, which links the series to the service's traces and logs; default the process's `OTEL_SERVICE_NAME` |
| `auth`, `headers` | credentials of the endpoint |
| `options` | settings of single methods, and `max_body_bytes`, the largest answer read from an HTTP endpoint (32 MiB) |

An agent that does not run as root cannot see the path of another user's program. It then knows the program by the name
it was started with, so write `"exe": "java"`, not the path.

`collectors.runtimes` sets the interval for all targets, `detect: false` stops the detection, and `detect_interval`
changes how often it runs.

To see what a node would send, without sending it: `krm test --collector runtimes`.

### Credentials

Configurations are readable by everyone who may see the node, so a password, token, cookie or header value is refused
there, also inside a URL (`http://user:password@…`). Store it as a [secret](../../scripts/config-and-secrets.md) and name it:

```json
{"name": "web", "runtime": "node", "endpoint": "https://10.0.0.7/metrics",
 "auth": {"username": "krm", "password": "vault:web-metrics"}}
```

Ket sends the value only to the agents whose configuration names it. A new value reaches them within seconds. The same
works in `transport.otlp.headers`.

Whoever writes such a reference decides where the secret goes. Adding one, or changing a target that has one other than
its name, `labels`, `interval` or `timeout`, therefore needs the permission `secrets:reveal` besides `monitors:write`, in
a node's configuration, a profile and the environment's defaults alike. A model can never do it.

## JVM

Methods, in the order `auto` tries them: `hsperfdata`, `jolokia`, `prometheus`.

`hsperfdata` is the file `jstat` reads. HotSpot JVMs write it unless they run with `-XX:-UsePerfData`; checked on JDK 17,
21 and 25 with G1, Serial and ZGC. The agent must run as the JVM's user or as root.

`jolokia` needs a Jolokia agent whose policy allows reading `java.lang` (`endpoint` without a path means `/jolokia`).
`prometheus` reads the JMX exporter and Micrometer.

Metrics: `jvm.memory.*` per pool, `jvm.gc.*` per collector, `jvm.thread.*`, `jvm.class.*`, `jvm.safepoint.*`,
`jvm.compilation.duration`.

## Node.js

Methods: `prometheus` (prom-client's default metrics), `inspector`.

`inspector` works on a process that runs with `--inspect`. It asks V8 for the heap and reads event loop utilization and
the number of active handles with one fixed expression that changes nothing.

Two options go further, and both are off:

| Option | What it does |
|---|---|
| `allow_inspector_signal` | sends `SIGUSR1` to a process without `--inspect`, which opens its inspector on 127.0.0.1:9229 until the process ends. Anyone who can reach that port can run code in the process. Not on Windows |
| `event_loop_delay` | keeps a delay histogram inside the process, for `nodejs.eventloop.delay.*` |

Metrics: `v8js.memory.heap.*` per space, `v8js.gc.*` and `nodejs.eventloop.delay.*` (prom-client),
`nodejs.eventloop.utilization`, `nodejs.memory.external`, `nodejs.active_handles`, `nodejs.active_requests`.

## Python

Methods: `prometheus` (the default collectors of `prometheus_client`), `py-spy`.

`py-spy` runs `py-spy dump` on the process, at most once a minute, for active threads and threads that hold the GIL. It
pauses the process for the moment of the read. Install [py-spy](https://github.com/benfred/py-spy) and name its path; Ket
does not ship it:

```json
{"name": "worker", "runtime": "python", "match": {"cmdline": "*celery*"},
 "options": {"py_spy_path": "/usr/local/bin/py-spy", "sampler_interval": "5m"}}
```

It needs root, or `krm service install --cap CAP_SYS_PTRACE` on Linux.

Metrics: `cpython.gc.*` per generation, `cpython.thread.count`, `cpython.thread.active`, `cpython.gil.holders`.

## Go

Methods: `expvar`, `pprof`, `prometheus`. A Go program answers none of them on its own. Import the package for what you
want and give the target the address it listens on:

```go
import (
    _ "expvar"         // /debug/vars: heap, GC
    _ "net/http/pprof" // /debug/pprof/goroutine: goroutine count
)
```

`auto` reads both when both answer. `expvar` also shows the program's command line, so keep that port private.

Metrics: `go.memory.*`, `go.gc.*`, `go.goroutine.count`; `go.processor.limit` with client_golang.

## .NET

Methods: `eventpipe`, `dotnet-counters`.

`eventpipe` uses the diagnostics port that every process since .NET Core 3.0 opens, unless it runs with
`DOTNET_EnableDiagnostics=0`. Checked on .NET 8 and 10. The agent must run as the process's user or as root.

When that port does not answer, `options.dotnet_counters_path` lets the agent run Microsoft's `dotnet-counters` instead.
It gives the current values, but no totals such as the number of exceptions.

Metrics: `dotnet.gc.*`, `dotnet.thread_pool.*`, `dotnet.exceptions`, `dotnet.monitor.lock_contentions`,
`dotnet.process.*`, `dotnet.timer.count`, `dotnet.assembly.count`.

## BEAM (Elixir, Erlang, Gleam)

Methods: `prometheus` (PromEx, `prometheus.erl`, `telemetry_metrics_prometheus`), `distribution`.

`distribution` connects to the node as a hidden node. It needs the node's name and cookie:

```json
{"name": "shop", "runtime": "beam", "match": {"exe": "beam.smp"},
 "options": {"node": "shop@127.0.0.1", "cookie": "vault:shop-cookie"}}
```

A cookie gives full control of a node, so think about where you store it. The agent itself can only ask for a fixed list
of values: `erlang:memory`, `erlang:statistics`, `erlang:system_info` counts and limits, and names and sizes of ETS
tables. Reading the reductions resets the "since last call" value of `erlang:statistics(reductions)`.

| Option | Meaning |
|---|---|
| `dist_port`, `epmd_port` | the node's distribution port when it does not use epmd, or epmd's port when it is not 4369 |
| `ets_top` | how many ETS tables to report, largest first (20) |
| `allow_scheduler_wall_time` | turns on scheduler time accounting in the node, needed for `beam.scheduler.utilization`. It stays on until the node restarts |

Metrics: `beam.memory.*`, `beam.run_queue.length`, `beam.scheduler.*`, `beam.reductions`, `beam.process.*`,
`beam.port.*`, `beam.atom.*`, `beam.ets.*`, `beam.gc.*`, `beam.io`.

## Ruby

Methods: `prometheus` (`prometheus_exporter`, Yabeda), `rbspy`.

`rbspy` runs `rbspy snapshot` on the process, at most once a minute, and reports how deep the running Ruby stack is, 0
when no Ruby code runs. Set `options.rbspy_path`; permissions are those of py-spy.

Metrics: `ruby.gc.*`, `ruby.heap.*`, `ruby.objects.allocated`, `ruby.thread.count`, `ruby.yjit.code_size`,
`ruby.thread.stack_depth` (rbspy).

## PHP-FPM

Methods: `fpm-status`, `prometheus` (OPcache exporters).

Set `pm.status_path = /status` in the pool. The agent can ask the pool directly, so the page need not be public:

```json
{"name": "shop", "runtime": "php", "endpoint": "unix:///run/php/php8.4-fpm.sock"}
```

`endpoint` is `unix:///path`, `fcgi://host:port`, or the `http(s)` URL of the page. Another path goes into the URL or
`options.status_path`. For a socket, the agent's user must be in the pool's `listen.group`
(`krm service install --group www-data`). The list of running requests is never read, because it holds their URLs.

Metrics: `php.fpm.*` per pool, `php.opcache.*`.

## What gets recorded

Changing the BEAM attach, py-spy, rbspy or the inspector signal of a node or profile is written to the
[audit log](../../admin/audit-log.md) with the target and what it allows.

## When a target cannot be read

`krm.runtime.up` of the target is 0, the **Runtimes** tab shows **Down**, and the node's status names the target's
problem and what to do:

| Message | Fix |
|---|---|
| `cannot read …hsperfdata…: run krm as the JVM's user, or as root` | `krm service install --run-as root` |
| `the vault secret "…" is not set` | add the secret to the node's environment |
| `… answered 401: set the target's auth or headers` | see [Credentials](#credentials) |
| `no answer within …: raise the target's timeout` | set `timeout`, up to `1m` |
| `… answered more than … bytes` | raise `options.max_body_bytes`, or name a smaller page |
| `cannot connect to …` | check the address, and that the application listens where the agent runs |
| `no inspector at …` | start Node.js with `--inspect`, or set `allow_inspector_signal` |
| `the BEAM node refused the cookie` | store the value of `erlang:get_cookie()` of that node |

The agent checks HTTPS endpoints against the system's certificates: add a private authority there.

In a container, the agent sees other processes only with the host's process list and files, as the commands of **Add
node** set up. `match.systemd_unit` and `match.container` work on Linux only.
