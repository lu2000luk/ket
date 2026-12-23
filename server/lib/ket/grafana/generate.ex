defmodule Ket.Grafana.Generate do
  @moduledoc """
  The Grafana dashboards Ket generates for an environment (26 §17.2): plain Grafana dashboard JSON over the Ket data
  sources `Ket.Grafana` provisions (`ket-prom-<env>`, `ket-loki-<env>`, `ket-tempo-<env>`).

  | Key | Dashboard | Data sources |
  |---|---|---|
  | `fleet` | Nodes: fleet (reporting monitors, CPU, memory, fullest disk, network; links to `node`) | Prometheus |
  | `node` | Nodes: node (`$monitor`: CPU by state and per core, load, memory, swap, disks, network, temperatures, top processes, logs; Live panels with `live_push`) | Prometheus, Loki |
  | `containers`, `gpus` | per container and per GPU panels | Prometheus |
  | `runtime-<name>` | one per runtime in use (`jvm`, `nodejs`, `python`, `go`, `dotnet`, `beam`, `ruby`, `php`), with `$monitor` and `$target` | Prometheus |
  | `requests` | trace rate, errors and p95 by service (TraceQL metrics), kept requests by status, slowest traces | Tempo, Loki |
  | `logs` | volume by level and service, the live logs panel | Loki |
  | `ai` | AI gateway requests, tokens, cost, p95 latency and errors by model and provider | Prometheus |
  | `scripts` | invocations, errors and p95 duration by script and hook | Prometheus |
  | `ket-self` | the self-monitors' BEAM and Ket internals (26 §10.3) | Prometheus |
  | `railway` | Railway: services (CPU, memory and its share of the limit, network, HTTP requests and p99, volumes; links to `railway-service`), with `railway: true` (27 §8.4) | Prometheus |
  | `railway-service` | Railway: service (`$service`: per replica CPU, memory, limit share, network, ephemeral disk; HTTP by status and latency quantiles; volumes) | Prometheus |
  | `cloudflare` | Cloudflare: workers (requests, error ratio, p99 CPU and wall time, subrequests, zone traffic and security events; links to `cloudflare-worker`), with `cloudflare: true` (28 §15.4) | Prometheus |
  | `cloudflare-worker` | Cloudflare: worker (`$script`: requests by status, error ratio, CPU and wall time quantiles, subrequests) | Prometheus |

  Metric names are the KRM (OpenTelemetry) names turned into Prometheus names by the rules of the PromQL API
  (`Ket.Obs.PromQL.Compile.families/1`), so the panels read what `/obs/v1/prometheus` serves. The `ai` and
  `scripts` dashboards read product metrics (21 §5.4); `product_metrics/0` lists the definitions they need.

  Every dashboard: uid `ket-<env hash>-<key>` (Grafana uids are at most 40 characters, an env id alone is 30),
  title "Ket · …", tags `ket` and `generated`, `refresh: 10s`, `time: now-1h`, Ket's annotations (tag `ket`)
  and a link back to the matching Ket page. `canonical/1` orders every object's keys, so the JSON and its
  hash are stable.
  """

  alias Ket.Obs.ProductMetrics
  alias Ket.Obs.PromQL.Compile

  @schema_version 39
  @runtimes ~w(jvm nodejs python go dotnet beam ruby php)
  @runtime_titles %{
    "jvm" => "JVM",
    "nodejs" => "Node.js",
    "python" => "Python",
    "go" => "Go",
    "dotnet" => ".NET",
    "beam" => "BEAM",
    "ruby" => "Ruby",
    "php" => "PHP-FPM"
  }
  @runtime_aliases %{
    "java" => "jvm",
    "node" => "nodejs",
    "cpython" => "python",
    "golang" => "go",
    ".net" => "dotnet",
    "erlang" => "beam",
    "elixir" => "beam",
    "php-fpm" => "php",
    "php_fpm" => "php"
  }

  # {name, source, measure, labels} of the product metrics the `ai` and `scripts` dashboards read
  @product_metrics [
    {"ai_requests", "ai", "requests", ["model", "provider", "alias", "status_class"]},
    {"ai_errors", "ai", "errors", ["model", "provider"]},
    {"ai_tokens", "ai", "tokens", ["model", "provider"]},
    {"ai_cost", "ai", "cost", ["model", "provider"]},
    {"ai_latency", "ai", "latency", ["model"]},
    {"script_invocations", "scripts", "invocations", ["script", "hook"]},
    {"script_errors", "scripts", "errors", ["script", "hook"]},
    {"script_duration", "scripts", "duration", ["script", "hook"]}
  ]

  @typedoc """
  What a generation needs: `env_id`, `links` (`%{page => url}`, nil when Ket has no public URL), `runtimes` in
  use, `live` (`%{stream, metrics}` with Grafana Live push on, else nil).
  """
  @type ctx :: %{
          required(:env_id) => String.t(),
          optional(:links) => map() | nil,
          optional(:runtimes) => [String.t()],
          optional(:live) => map() | nil,
          optional(:railway) => boolean(),
          optional(:cloudflare) => boolean()
        }

  @doc "The runtimes that get a dashboard."
  def runtimes, do: @runtimes

  @doc "A runtime label value as a dashboard runtime (`node` → `nodejs`), or nil."
  @spec runtime(String.t()) :: String.t() | nil
  def runtime(value) do
    v = String.downcase(value)
    v = Map.get(@runtime_aliases, v, v)
    if v in @runtimes, do: v
  end

  @doc "The keys generated for `runtimes` (and the Railway and Cloudflare dashboards with their flag), in order."
  @spec keys([String.t()], boolean(), boolean()) :: [String.t()]
  def keys(runtimes, railway \\ false, cloudflare \\ false),
    do:
      ~w(fleet node containers gpus) ++
        Enum.map(Enum.filter(@runtimes, &(&1 in runtimes)), &("runtime-" <> &1)) ++
        ~w(requests logs ai scripts ket-self) ++
        if(railway, do: ~w(railway railway-service), else: []) ++
        if(cloudflare, do: ~w(cloudflare cloudflare-worker), else: [])

  @doc "The short stable hash of an env id in uids."
  @spec env_hash(String.t()) :: String.t()
  def env_hash(env_id),
    do: :sha256 |> :crypto.hash(env_id) |> Base.encode16(case: :lower) |> binary_part(0, 10)

  @doc "The dashboard uid of `key` in `env_id`."
  @spec uid(String.t(), String.t()) :: String.t()
  def uid(env_id, key), do: "ket-#{env_hash(env_id)}-#{key}"

  @doc "The data source uids of `env_id` (26 §17.1)."
  @spec ds_uids(String.t()) :: %{prom: String.t(), loki: String.t(), tempo: String.t()}
  def ds_uids(env_id),
    do: %{prom: "ket-prom-#{env_id}", loki: "ket-loki-#{env_id}", tempo: "ket-tempo-#{env_id}"}

  @doc "The Grafana Live stream id of `env_id` (`POST /api/live/push/<stream>`)."
  @spec stream(String.t()) :: String.t()
  def stream(env_id), do: "ket_" <> env_id

  @doc """
  The product metric definitions (`product_metrics.create` input) the generated dashboards read, by key:
  `%{"ai" => [...], "scripts" => [...]}`.
  """
  @spec product_metrics() :: %{String.t() => [map()]}
  def product_metrics do
    @product_metrics
    |> Enum.map(fn {name, source, measure, labels} ->
      {if(source == "ai", do: "ai", else: "scripts"),
       %{
         name: name,
         source: source,
         measure: measure,
         labels: labels,
         interval_s: 60,
         max_series: 200,
         store: true,
         description: "For the Ket Grafana dashboards"
       }}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The Prometheus name of a KRM or OTel metric `name` in `unit` of `kind` (`gauge`, `counter`, `histogram`)."
  @spec prom(String.t(), String.t(), String.t()) :: String.t()
  def prom(name, unit, kind) do
    {k, mono} =
      case kind do
        "counter" -> {"sum", 1}
        "histogram" -> {"histogram", 0}
        _ -> {"gauge", 0}
      end

    [%{prom: p} | _] = Compile.families([[name, k, unit, mono]])
    String.replace_suffix(p, "_bucket", "")
  end

  @doc "Every generated dashboard of `ctx`: `[%{key, title, uid, json}]` (`json` a map; `encode/1` writes it)."
  @spec dashboards(ctx()) :: [map()]
  def dashboards(ctx) do
    ctx =
      Map.merge(%{links: nil, runtimes: [], live: nil, railway: false, cloudflare: false}, ctx)

    for key <- keys(ctx.runtimes, ctx.railway, ctx.cloudflare) do
      {title, page, vars, panels} = build(key, ctx)
      uid = uid(ctx.env_id, key)

      json =
        %{
          "uid" => uid,
          "title" => "Ket · " <> title,
          "tags" => ["ket", "generated"],
          "timezone" => "browser",
          "schemaVersion" => @schema_version,
          "editable" => true,
          "graphTooltip" => 1,
          "refresh" => "10s",
          "time" => %{"from" => "now-1h", "to" => "now"},
          "description" => "Generated by Ket; Ket keeps it in sync.",
          "templating" => %{"list" => vars},
          "annotations" => %{"list" => annotations()},
          "links" => links(ctx.links, page),
          "panels" => layout(panels)
        }

      %{key: key, title: "Ket · " <> title, uid: uid, json: json}
    end
  end

  @doc "`term` with every map turned into a `Jason.OrderedObject` with sorted keys (stable JSON and hashes)."
  @spec canonical(term()) :: term()
  def canonical(%Jason.OrderedObject{} = o), do: o

  def canonical(%{} = m),
    do:
      m
      |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Jason.OrderedObject.new()

  def canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  def canonical(v), do: v

  @doc "A dashboard's canonical JSON text."
  @spec encode(term(), keyword()) :: String.t()
  def encode(json, opts \\ []), do: Jason.encode!(canonical(json), opts)

  @doc "The SHA-256 (hex) of a dashboard's canonical JSON."
  @spec hash(term()) :: String.t()
  def hash(json),
    do: :sha256 |> :crypto.hash(Jason.encode!(canonical(json))) |> Base.encode16(case: :lower)

  # --- dashboards ---------------------------------------------------------------------------------------------------

  defp build("fleet", ctx) do
    node = uid(ctx.env_id, "node")

    link = [
      %{
        "title" => "Node",
        "url" => "/d/#{node}?var-monitor=${__field.labels.monitor}&${__url_time_range}"
      }
    ]

    {"Nodes: fleet", "nodes", [],
     [
       stat("Reporting nodes", prom_t(ctx, "count(count by (monitor) (#{up()}))", "")),
       state("Reporting", prom_t(ctx, "count by (monitor) (#{up()})", "{{monitor}}"), 18),
       ts(
         "CPU",
         prom_t(ctx, "sum by (monitor) (#{cpu()}{state!=\"idle\"})", "{{monitor}}"),
         "percentunit",
         links: link
       ),
       ts(
         "Memory used",
         prom_t(ctx, "avg by (monitor) (#{mem_util()})", "{{monitor}}"),
         "percentunit",
         links: link
       ),
       ts(
         "Fullest disk",
         prom_t(ctx, "max by (monitor) (#{disk_util()})", "{{monitor}}"),
         "percentunit",
         links: link
       ),
       ts(
         "Network",
         prom_t(ctx, "sum by (monitor) (#{rate(net_io(), "")})", "{{monitor}}"),
         "Bps",
         links: link
       )
     ]}
  end

  defp build("node", ctx) do
    m = ~s(monitor=~"$monitor")
    loki = ds(ctx, :loki)

    panels =
      [
        ts(
          "CPU by state",
          prom_t(ctx, "avg by (state) (#{cpu()}{#{m}, state!=\"idle\"})", "{{state}}"),
          "percentunit",
          stack: true
        ),
        ts(
          "CPU per core",
          prom_t(ctx, "sum by (cpu) (#{core()}{#{m}, state!=\"idle\"})", "cpu {{cpu}}"),
          "percentunit"
        ),
        ts("Load", prom_t(ctx, "avg by (monitor) (#{load()}{#{m}})", "{{monitor}}"), "short"),
        ts("Memory", prom_t(ctx, "avg by (state) (#{mem_usage()}{#{m}})", "{{state}}"), "bytes",
          stack: true
        ),
        ts("Swap", prom_t(ctx, "avg by (state) (#{swap()}{#{m}})", "{{state}}"), "bytes"),
        ts(
          "Disk usage",
          prom_t(ctx, "max by (mountpoint) (#{disk_util()}{#{m}})", "{{mountpoint}}"),
          "percentunit"
        ),
        ts(
          "Disk IO",
          prom_t(ctx, "sum by (direction) (#{rate(disk_io(), m)})", "{{direction}}"),
          "Bps"
        ),
        ts(
          "Network",
          prom_t(ctx, "sum by (direction) (#{rate(net_io(), m)})", "{{direction}}"),
          "Bps"
        ),
        ts(
          "Temperatures",
          prom_t(
            ctx,
            "max by (sensor) (#{prom("hw.temperature", "Cel", "gauge")}{#{m}})",
            "{{sensor}}"
          ),
          "celsius"
        ),
        table(
          "Top processes",
          prom_t(
            ctx,
            "topk(10, max by (process_name) (#{prom("process.cpu.utilization", "1", "gauge")}{#{m}}))",
            "{{process_name}}",
            instant: true
          ),
          "percentunit"
        ),
        logs("Logs", [loki_t(loki, ~s({source="krm", ket_krm_monitor=~"$monitor"}))])
      ] ++ live_panels(ctx)

    {"Nodes: node", "nodes", [monitor_var(ctx, true)], panels}
  end

  defp build("containers", ctx) do
    m = ~s(monitor=~"$monitor")
    by = "monitor, container_name"

    {"Containers", "nodes", [monitor_var(ctx, true)],
     [
       ts(
         "CPU",
         prom_t(
           ctx,
           "avg by (#{by}) (#{prom("container.cpu.usage", "{cpu}", "gauge")}{#{m}})",
           "{{monitor}} {{container_name}}"
         ),
         "short"
       ),
       ts(
         "Memory",
         prom_t(
           ctx,
           "avg by (#{by}) (#{prom("container.memory.usage", "By", "gauge")}{#{m}})",
           "{{monitor}} {{container_name}}"
         ),
         "bytes"
       ),
       ts(
         "Network",
         prom_t(
           ctx,
           "sum by (container_name, direction) (#{rate(prom("container.network.io", "By", "counter"), m)})",
           "{{container_name}} {{direction}}"
         ),
         "Bps"
       ),
       ts(
         "Disk IO",
         prom_t(
           ctx,
           "sum by (container_name, direction) (#{rate(prom("container.disk.io", "By", "counter"), m)})",
           "{{container_name}} {{direction}}"
         ),
         "Bps"
       ),
       ts(
         "Restarts",
         prom_t(
           ctx,
           "sum by (#{by}) (increase(#{prom("container.restarts", "{restart}", "counter")}{#{m}}[$__range]))",
           "{{monitor}} {{container_name}}"
         ),
         "short"
       )
     ]}
  end

  defp build("gpus", ctx) do
    m = ~s(monitor=~"$monitor")

    gpu = fn title, name, unit, agg, gunit ->
      ts(
        title,
        prom_t(
          ctx,
          "#{agg} by (monitor, gpu) (#{prom(name, unit, "gauge")}{#{m}})",
          "{{monitor}} {{gpu}}"
        ),
        gunit
      )
    end

    {"GPUs", "nodes", [monitor_var(ctx, true)],
     [
       gpu.("Utilization", "hw.gpu.utilization", "1", "avg", "percentunit"),
       gpu.("Memory used", "hw.gpu.memory.usage", "By", "avg", "bytes"),
       gpu.("Temperature", "hw.gpu.temperature", "Cel", "max", "celsius"),
       gpu.("Power", "hw.gpu.power", "W", "avg", "watt")
     ]}
  end

  defp build("runtime-" <> rt, ctx) do
    first = rt |> runtime_panels() |> hd() |> elem(1)

    {"Runtime: #{@runtime_titles[rt]}", "nodes",
     [
       monitor_var(ctx, true),
       target_var(ctx, prom(first, unit_of(rt, first), kind_of(rt, first)))
     ], for(p <- runtime_panels(rt), do: runtime_panel(ctx, p))}
  end

  defp build("requests", ctx) do
    tempo = ds(ctx, :tempo)
    loki = ds(ctx, :loki)

    {"Requests and traces", "traces", [],
     [
       ts(
         "Spans per second by service",
         [tempo_metrics(tempo, "{ } | rate() by (resource.service.name)")],
         "reqps"
       ),
       ts(
         "Errors per second by service",
         [tempo_metrics(tempo, "{ status = error } | rate() by (resource.service.name)")],
         "reqps"
       ),
       ts(
         "Duration p95 by service",
         [
           tempo_metrics(
             tempo,
             "{ } | quantile_over_time(duration, .95) by (resource.service.name)"
           )
         ],
         "s"
       ),
       ts(
         "Kept requests by status",
         [
           loki_t(
             loki,
             ~s|sum by (status) (count_over_time({__ket__="requests"} [$__auto]))|,
             "{{status}}"
           )
         ],
         "short",
         stack: true
       ),
       %{
         "type" => "table",
         "title" => "Slowest traces",
         "datasource" => tempo,
         "gridPos" => %{"w" => 24, "h" => 10},
         "targets" => [
           %{
             "refId" => "A",
             "datasource" => tempo,
             "queryType" => "traceql",
             "query" => "{ duration > 1s }",
             "limit" => 20,
             "tableType" => "traces"
           }
         ]
       }
     ]}
  end

  defp build("logs", ctx) do
    loki = ds(ctx, :loki)

    {"Logs", "logs", [],
     [
       ts(
         "Volume by level",
         [
           loki_t(
             loki,
             ~s|sum by (level) (count_over_time({service_name=~".+"} [$__auto]))|,
             "{{level}}"
           )
         ],
         "short",
         stack: true
       ),
       ts(
         "Volume by service",
         [
           loki_t(
             loki,
             ~s|sum by (service_name) (count_over_time({service_name=~".+"} [$__auto]))|,
             "{{service_name}}"
           )
         ],
         "short",
         stack: true
       ),
       logs("Logs", [loki_t(loki, ~s({service_name=~".+"}))], 24, 14)
     ]}
  end

  defp build("ai", ctx) do
    req = pm("ai_requests", "counter")
    tok = pm("ai_tokens", "counter")
    cost = pm("ai_cost", "counter")
    err = pm("ai_errors", "counter")
    lat = pm("ai_latency", "histogram")

    {"AI gateway", "ai", [],
     [
       ts(
         "Requests by model",
         prom_t(ctx, "sum by (model) (#{rate(req, "")})", "{{model}}"),
         "reqps"
       ),
       ts(
         "Requests by provider",
         prom_t(ctx, "sum by (provider) (#{rate(req, "")})", "{{provider}}"),
         "reqps"
       ),
       ts(
         "Tokens by model",
         prom_t(ctx, "sum by (model) (#{rate(tok, "")})", "{{model}}"),
         "short"
       ),
       ts(
         "Cost by model",
         prom_t(ctx, "sum by (model) (increase(#{cost}[$__rate_interval]))", "{{model}}"),
         "currencyUSD"
       ),
       ts(
         "Latency p95 by model",
         prom_t(
           ctx,
           "histogram_quantile(0.95, sum by (le, model) (#{rate(lat <> "_bucket", "")}))",
           "{{model}}"
         ),
         "ms"
       ),
       ts(
         "Errors by model",
         prom_t(ctx, "sum by (model) (#{rate(err, "")})", "{{model}}"),
         "reqps"
       )
     ]}
  end

  defp build("scripts", ctx) do
    inv = pm("script_invocations", "counter")
    err = pm("script_errors", "counter")
    dur = pm("script_duration", "histogram")

    {"Scripts", "scripts", [],
     [
       ts(
         "Invocations by script",
         prom_t(ctx, "sum by (script) (#{rate(inv, "")})", "{{script}}"),
         "ops"
       ),
       ts(
         "Invocations by hook",
         prom_t(ctx, "sum by (hook) (#{rate(inv, "")})", "{{hook}}"),
         "ops"
       ),
       ts(
         "Errors by script",
         prom_t(ctx, "sum by (script) (#{rate(err, "")})", "{{script}}"),
         "ops"
       ),
       ts(
         "Duration p95 by script",
         prom_t(
           ctx,
           "histogram_quantile(0.95, sum by (le, script) (#{rate(dur <> "_bucket", "")}))",
           "{{script}}"
         ),
         "ms"
       )
     ]}
  end

  defp build("ket-self", ctx) do
    m = ~s(monitor=~"ket@.*")

    {"Ket self", "nodes", [],
     [
       ts(
         "Scheduler utilization",
         prom_t(
           ctx,
           "avg by (monitor) (#{prom("beam.scheduler.utilization.total", "1", "gauge")}{#{m}})",
           "{{monitor}}"
         ),
         "percentunit"
       ),
       ts(
         "Run queue",
         prom_t(
           ctx,
           "max by (monitor, type) (#{prom("beam.run_queue", "{task}", "gauge")}{#{m}})",
           "{{monitor}} {{type}}"
         ),
         "short"
       ),
       ts(
         "BEAM memory",
         prom_t(ctx, "avg by (type) (#{prom("beam.memory", "By", "gauge")}{#{m}})", "{{type}}"),
         "bytes",
         stack: true
       ),
       ts(
         "Processes",
         prom_t(
           ctx,
           "max by (monitor) (#{prom("beam.processes", "{process}", "gauge")}{#{m}})",
           "{{monitor}}"
         ),
         "short"
       ),
       ts(
         "Reductions",
         prom_t(
           ctx,
           "sum by (monitor) (#{rate(prom("beam.reductions", "{reduction}", "counter"), m)})",
           "{{monitor}}"
         ),
         "short"
       ),
       ts(
         "WAL bytes",
         prom_t(
           ctx,
           "max by (monitor) (#{prom("ket.ingest.wal.bytes", "By", "gauge")}{#{m}})",
           "{{monitor}}"
         ),
         "bytes"
       ),
       ts(
         "Oban queue depth",
         prom_t(
           ctx,
           "max by (queue) (#{prom("ket.oban.queue.depth", "{job}", "gauge")}{#{m}})",
           "{{queue}}"
         ),
         "short"
       ),
       ts(
         "HTTP requests",
         prom_t(
           ctx,
           "sum by (monitor) (#{rate(prom("ket.http.requests.total", "{request}", "counter"), m)})",
           "{{monitor}}"
         ),
         "reqps"
       )
     ]}
  end

  # --- runtimes -----------------------------------------------------------------------------------------------------

  # {title, otel name, unit, kind, aggregation, by, grafana unit, extra matcher}
  # 27 §8.4: Railway series are KRM series with job="railway"; service series have no replica id
  defp build("railway", ctx) do
    svc = uid(ctx.env_id, "railway-service")
    s = ~s(job="railway", railway_replica_id="")

    link = [
      %{
        "title" => "Service",
        "url" => "/d/#{svc}?var-service=${__field.labels.railway_service}&${__url_time_range}"
      }
    ]

    {"Railway: services", "nodes", [],
     [
       stat(
         "Running replicas",
         prom_t(ctx, ~s|count(#{rw_cpu()}{job="railway", railway_replica_id!=""})|, "")
       ),
       ts(
         "CPU",
         prom_t(ctx, "sum by (railway_service) (#{rw_cpu()}{#{s}})", "{{railway_service}}"),
         "short",
         links: link
       ),
       ts(
         "Memory",
         prom_t(ctx, "sum by (railway_service) (#{rw_mem()}{#{s}})", "{{railway_service}}"),
         "bytes",
         links: link
       ),
       ts(
         "Memory of the limit, fullest replica",
         prom_t(
           ctx,
           ~s|max by (railway_service) (#{rw_mem_util()}{job="railway", railway_replica_id!=""})|,
           "{{railway_service}}"
         ),
         "percentunit",
         links: link
       ),
       ts(
         "Network",
         prom_t(
           ctx,
           "sum by (railway_service, network_io_direction) (#{rate(rw_net(), s)})",
           "{{railway_service}} {{network_io_direction}}"
         ),
         "Bps"
       ),
       ts(
         "HTTP requests",
         prom_t(
           ctx,
           ~s|sum by (railway_service) (#{rate(rw_http(), ~s(job="railway"))})|,
           "{{railway_service}}"
         ),
         "reqps"
       ),
       ts(
         "HTTP p99",
         prom_t(
           ctx,
           ~s|max by (railway_service) (#{rw_latency()}{job="railway", quantile="0.99"})|,
           "{{railway_service}}"
         ),
         "ms"
       ),
       ts(
         "Volumes",
         prom_t(
           ctx,
           ~s|max by (railway_service, railway_volume) (#{prom("railway.volume.utilization", "1", "gauge")}{job="railway"})|,
           "{{railway_service}} {{railway_volume}}"
         ),
         "percentunit"
       )
     ]}
  end

  defp build("railway-service", ctx) do
    r = ~s(job="railway", railway_service=~"$service", railway_replica_id!="")
    s = ~s(job="railway", railway_service=~"$service")
    by = "railway_replica_id, railway_region"
    legend = "{{railway_replica_id}} {{railway_region}}"

    {"Railway: service", "nodes", [service_var(ctx)],
     [
       ts("CPU", prom_t(ctx, "sum by (#{by}) (#{rw_cpu()}{#{r}})", legend), "short"),
       ts("Memory", prom_t(ctx, "sum by (#{by}) (#{rw_mem()}{#{r}})", legend), "bytes"),
       ts(
         "Memory of the limit",
         prom_t(ctx, "max by (#{by}) (#{rw_mem_util()}{#{r}})", legend),
         "percentunit"
       ),
       ts(
         "Network",
         prom_t(
           ctx,
           "sum by (railway_replica_id, network_io_direction) (#{rate(rw_net(), r)})",
           "{{railway_replica_id}} {{network_io_direction}}"
         ),
         "Bps"
       ),
       ts(
         "Ephemeral disk",
         prom_t(
           ctx,
           "max by (#{by}) (#{prom("container.filesystem.usage", "By", "gauge")}{#{r}})",
           legend
         ),
         "bytes"
       ),
       ts(
         "HTTP requests by status",
         prom_t(
           ctx,
           "sum by (http_response_status_code) (#{rate(rw_http(), s)})",
           "{{http_response_status_code}}"
         ),
         "reqps",
         stack: true
       ),
       ts(
         "HTTP latency",
         prom_t(ctx, "max by (quantile) (#{rw_latency()}{#{s}})", "p{{quantile}}"),
         "ms"
       ),
       ts(
         "Volumes",
         prom_t(
           ctx,
           "max by (railway_volume) (#{prom("railway.volume.usage", "By", "gauge")}{#{s}})",
           "{{railway_volume}}"
         ),
         "bytes"
       )
     ]}
  end

  # 28 §15.4: Cloudflare series are KRM series with job="cloudflare", one point a minute
  defp build("cloudflare", ctx) do
    j = ~s(job="cloudflare")
    worker = uid(ctx.env_id, "cloudflare-worker")
    by = "sum by (cloudflare_script)"
    legend = "{{cloudflare_script}}"

    link = [
      %{
        "title" => "Worker",
        "url" => "/d/#{worker}?var-script=${__field.labels.cloudflare_script}&${__url_time_range}"
      }
    ]

    {"Cloudflare: workers", "nodes", [],
     [
       cf_ts("Requests", prom_t(ctx, "#{by} (#{rate(cf_requests(), j)})", legend), "reqps",
         links: link
       ),
       cf_ts(
         "Error ratio",
         prom_t(
           ctx,
           "#{by} (#{rate(cf_errors(), j)}) / #{by} (#{rate(cf_requests(), j)})",
           legend
         ),
         "percentunit",
         links: link
       ),
       cf_ts(
         "CPU time p99",
         prom_t(
           ctx,
           ~s|max by (cloudflare_script) (#{cf_cpu()}{#{j}, quantile="0.99"})|,
           legend
         ),
         "µs",
         links: link
       ),
       cf_ts(
         "Wall time p99",
         prom_t(
           ctx,
           ~s|max by (cloudflare_script) (#{cf_wall()}{#{j}, quantile="0.99"})|,
           legend
         ),
         "µs",
         links: link
       ),
       cf_ts(
         "Subrequests",
         prom_t(ctx, "#{by} (#{rate(cf_subrequests(), j)})", legend),
         "reqps",
         links: link
       ),
       cf_ts(
         "Zone requests by status",
         prom_t(
           ctx,
           "sum by (cloudflare_zone, http_response_status_class) (#{rate(prom("cloudflare.zone.requests", "{request}", "counter"), j)})",
           "{{cloudflare_zone}} {{http_response_status_class}}"
         ),
         "reqps",
         stack: true
       ),
       cf_ts(
         "Security events",
         prom_t(
           ctx,
           "sum by (cloudflare_zone, cloudflare_action) (#{rate(prom("cloudflare.security.events", "{event}", "counter"), j)})",
           "{{cloudflare_zone}} {{cloudflare_action}}"
         ),
         "short",
         stack: true
       )
     ]}
  end

  defp build("cloudflare-worker", ctx) do
    s = ~s(job="cloudflare", cloudflare_script=~"$script")

    {"Cloudflare: worker", "nodes", [script_var(ctx)],
     [
       cf_ts(
         "Requests by status",
         prom_t(
           ctx,
           "sum by (cloudflare_status) (#{rate(cf_requests(), s)})",
           "{{cloudflare_status}}"
         ),
         "reqps",
         stack: true
       ),
       cf_ts(
         "Error ratio",
         prom_t(ctx, "sum(#{rate(cf_errors(), s)}) / sum(#{rate(cf_requests(), s)})", "errors"),
         "percentunit"
       ),
       cf_ts(
         "CPU time",
         prom_t(ctx, "max by (quantile) (#{cf_cpu()}{#{s}})", "p{{quantile}}"),
         "µs"
       ),
       cf_ts(
         "Wall time",
         prom_t(ctx, "max by (quantile) (#{cf_wall()}{#{s}})", "p{{quantile}}"),
         "µs"
       ),
       cf_ts(
         "Subrequests",
         prom_t(ctx, "sum(#{rate(cf_subrequests(), s)})", "subrequests"),
         "reqps"
       )
     ]}
  end

  # a rate needs two points: one a minute means intervals of at least two
  defp cf_ts(title, targets, unit, opts \\ []),
    do: title |> ts(targets, unit, opts) |> Map.put("interval", "2m")

  defp runtime_panels("jvm"),
    do: [
      {"Heap used", "jvm.memory.used", "By", "gauge", "sum", "monitor, target", "bytes",
       ~s(jvm_memory_type="heap")},
      {"Non-heap used", "jvm.memory.used", "By", "gauge", "sum", "monitor, target", "bytes",
       ~s(jvm_memory_type="non_heap")},
      {"GC time", "jvm.gc.duration", "s", "counter", "rate", "monitor, target", "s", nil},
      {"Threads", "jvm.thread.count", "{thread}", "gauge", "avg", "monitor, target", "short",
       nil},
      {"Classes loaded", "jvm.class.count", "{class}", "gauge", "max", "monitor, target", "short",
       nil},
      {"CPU", "jvm.cpu.recent_utilization", "1", "gauge", "avg", "monitor, target", "percentunit",
       nil}
    ]

  defp runtime_panels("nodejs"),
    do: [
      {"Heap used", "v8js.memory.heap.used", "By", "gauge", "sum", "monitor, target", "bytes",
       nil},
      {"Event loop lag p99", "nodejs.eventloop.delay.p99", "s", "gauge", "max", "monitor, target",
       "s", nil},
      {"Event loop utilization", "nodejs.eventloop.utilization", "1", "gauge", "avg",
       "monitor, target", "percentunit", nil},
      {"GC pauses", "v8js.gc.duration", "s", "counter", "rate", "monitor, target", "s", nil}
    ]

  defp runtime_panels("python"),
    do: [
      {"GC collections", "cpython.gc.collections", "{collection}", "counter", "rate",
       "target, generation", "ops", nil},
      {"Objects collected", "cpython.gc.collected_objects", "{object}", "counter", "rate",
       "target, generation", "ops", nil},
      {"Threads", "cpython.thread.count", "{thread}", "gauge", "avg", "monitor, target", "short",
       nil},
      {"Memory", "krm.runtime.memory.usage", "By", "gauge", "sum", "monitor, target", "bytes",
       nil}
    ]

  defp runtime_panels("go"),
    do: [
      {"Goroutines", "go.goroutine.count", "{goroutine}", "gauge", "avg", "monitor, target",
       "short", nil},
      {"Heap in use", "go.memory.heap", "By", "gauge", "sum", "monitor, target", "bytes",
       ~s(state="inuse")},
      {"GC cycles", "go.gc.count", "{gc_cycle}", "counter", "rate", "monitor, target", "ops",
       nil},
      {"GOMAXPROCS", "go.processor.limit", "{thread}", "gauge", "max", "monitor, target", "short",
       nil}
    ]

  defp runtime_panels("dotnet"),
    do: [
      {"GC collections", "dotnet.gc.collections", "{collection}", "counter", "rate",
       "target, dotnet_gc_heap_generation", "ops", nil},
      {"GC heap size", "dotnet.gc.last_collection.heap.size", "By", "gauge", "avg",
       "target, dotnet_gc_heap_generation", "bytes", nil},
      {"Thread pool threads", "dotnet.thread_pool.thread.count", "{thread}", "gauge", "avg",
       "monitor, target", "short", nil},
      {"Thread pool queue", "dotnet.thread_pool.queue.length", "{work_item}", "gauge", "avg",
       "monitor, target", "short", nil},
      {"Exceptions", "dotnet.exceptions", "{exception}", "counter", "rate", "monitor, target",
       "ops", nil},
      {"Working set", "dotnet.process.memory.working_set", "By", "gauge", "avg",
       "monitor, target", "bytes", nil}
    ]

  defp runtime_panels("beam"),
    do: [
      {"Run queue", "beam.run_queue.length", "{task}", "gauge", "max", "monitor, target", "short",
       nil},
      {"Scheduler utilization", "beam.scheduler.utilization", "1", "gauge", "avg",
       "monitor, target", "percentunit", nil},
      {"Memory", "beam.memory.total", "By", "gauge", "avg", "monitor, target", "bytes", nil},
      {"Memory by type", "beam.memory", "By", "gauge", "avg", "target, type", "bytes", nil},
      {"Processes", "beam.process.count", "{process}", "gauge", "max", "monitor, target", "short",
       nil},
      {"Reductions", "beam.reductions", "{reduction}", "counter", "rate", "monitor, target",
       "ops", nil}
    ]

  defp runtime_panels("ruby"),
    do: [
      {"GC runs", "ruby.gc.count", "{run}", "counter", "rate", "monitor, target", "ops", nil},
      {"Live slots", "ruby.heap.live_slots", "{slot}", "gauge", "avg", "monitor, target", "short",
       nil},
      {"Allocated objects", "ruby.objects.allocated", "{object}", "counter", "rate",
       "monitor, target", "ops", nil},
      {"Threads", "ruby.thread.count", "{thread}", "gauge", "avg", "monitor, target", "short",
       nil}
    ]

  defp runtime_panels("php"),
    do: [
      {"Processes", "php.fpm.processes", "{process}", "gauge", "avg", "target, state", "short",
       nil},
      {"Listen queue", "php.fpm.listen_queue", "{connection}", "gauge", "max", "monitor, target",
       "short", nil},
      {"Accepted connections", "php.fpm.accepted_connections", "{connection}", "counter", "rate",
       "monitor, target", "ops", nil},
      {"Max children reached", "php.fpm.max_children_reached", "{event}", "counter", "increase",
       "monitor, target", "short", nil},
      {"Slow requests", "php.fpm.slow_requests", "{request}", "counter", "increase",
       "monitor, target", "short", nil}
    ]

  defp unit_of(rt, name),
    do: rt |> runtime_panels() |> Enum.find(&(elem(&1, 1) == name)) |> elem(2)

  defp kind_of(rt, name),
    do: rt |> runtime_panels() |> Enum.find(&(elem(&1, 1) == name)) |> elem(3)

  defp runtime_panel(ctx, {title, name, unit, kind, agg, by, gunit, extra}) do
    m = Enum.join([~s(monitor=~"$monitor"), ~s(target=~"$target") | List.wrap(extra)], ", ")
    p = prom(name, unit, kind)

    expr =
      case agg do
        "rate" -> "sum by (#{by}) (#{rate(p, m)})"
        "increase" -> "sum by (#{by}) (increase(#{p}{#{m}}[$__range]))"
        _ -> "#{agg} by (#{by}) (#{p}{#{m}})"
      end

    legend = by |> String.split(", ") |> Enum.map_join(" ", &"{{#{&1}}}")
    ts(title, prom_t(ctx, expr, legend), gunit)
  end

  # --- KRM names ----------------------------------------------------------------------------------------------------

  defp up, do: prom("system.uptime", "s", "gauge")
  defp cpu, do: prom("system.cpu.utilization", "1", "gauge")
  defp core, do: prom("krm.cpu.core.utilization", "1", "gauge")
  defp load, do: prom("system.cpu.load_average.1m", "{thread}", "gauge")
  defp mem_util, do: prom("system.memory.utilization", "1", "gauge")
  defp mem_usage, do: prom("system.memory.usage", "By", "gauge")
  defp swap, do: prom("system.paging.usage", "By", "gauge")
  defp disk_util, do: prom("system.filesystem.utilization", "1", "gauge")
  defp disk_io, do: prom("system.disk.io", "By", "counter")
  defp net_io, do: prom("system.network.io", "By", "counter")

  defp rw_cpu, do: prom("container.cpu.usage", "{cpu}", "gauge")
  defp rw_mem, do: prom("container.memory.usage", "By", "gauge")
  defp rw_mem_util, do: prom("railway.memory.utilization", "1", "gauge")
  defp rw_net, do: prom("container.network.io", "By", "counter")
  defp rw_http, do: prom("railway.http.requests", "{request}", "counter")
  defp rw_latency, do: prom("railway.http.duration", "ms", "gauge")

  defp cf_requests, do: prom("cloudflare.worker.requests", "{request}", "counter")
  defp cf_errors, do: prom("cloudflare.worker.errors", "{request}", "counter")
  defp cf_subrequests, do: prom("cloudflare.worker.subrequests", "{request}", "counter")
  defp cf_cpu, do: prom("cloudflare.worker.cpu_time", "us", "gauge")
  defp cf_wall, do: prom("cloudflare.worker.wall_time", "us", "gauge")

  defp pm(name, kind) do
    {_, source, measure, _} = Enum.find(@product_metrics, &(elem(&1, 0) == name))
    unit = ProductMetrics.Sources.measure(source, measure).unit
    prom(ProductMetrics.family(name, unit), unit || "", kind)
  end

  defp rate(name, ""), do: "rate(#{name}[$__rate_interval])"
  defp rate(name, matchers), do: "rate(#{name}{#{matchers}}[$__rate_interval])"

  # --- Grafana JSON -------------------------------------------------------------------------------------------------

  defp ds(ctx, which) do
    type = %{prom: "prometheus", loki: "loki", tempo: "tempo"}[which]
    %{"type" => type, "uid" => Map.fetch!(ds_uids(ctx.env_id), which)}
  end

  defp prom_t(ctx, expr, legend, opts \\ []) do
    base = %{
      "refId" => "A",
      "datasource" => ds(ctx, :prom),
      "expr" => expr,
      "legendFormat" => legend
    }

    [
      if(opts[:instant],
        do: Map.merge(base, %{"instant" => true, "range" => false, "format" => "table"}),
        else: Map.put(base, "range", true)
      )
    ]
  end

  defp loki_t(ds, expr, legend \\ nil) do
    %{"refId" => "A", "datasource" => ds, "expr" => expr, "queryType" => "range"}
    |> then(&if(legend, do: Map.put(&1, "legendFormat", legend), else: &1))
  end

  defp tempo_metrics(ds, q),
    do: %{
      "refId" => "A",
      "datasource" => ds,
      "queryType" => "traceql",
      "query" => q,
      "metricsQueryType" => "range"
    }

  defp ts(title, targets, unit, opts \\ []) do
    custom =
      %{
        "drawStyle" => "line",
        "lineWidth" => 1,
        "fillOpacity" => if(opts[:stack], do: 20, else: 10)
      }
      |> then(&if(opts[:stack], do: Map.put(&1, "stacking", %{"mode" => "normal"}), else: &1))

    defaults =
      %{"unit" => unit, "custom" => custom}
      |> then(&if(opts[:links], do: Map.put(&1, "links", opts[:links]), else: &1))

    %{
      "type" => "timeseries",
      "title" => title,
      "datasource" => hd(targets)["datasource"],
      "gridPos" => %{"w" => 12, "h" => 8},
      "targets" => targets,
      "fieldConfig" => %{"defaults" => defaults, "overrides" => []},
      "options" => %{
        "legend" => %{"displayMode" => "list", "placement" => "bottom", "showLegend" => true},
        "tooltip" => %{"mode" => "multi", "sort" => "desc"}
      }
    }
  end

  defp stat(title, targets),
    do: %{
      "type" => "stat",
      "title" => title,
      "datasource" => hd(targets)["datasource"],
      "gridPos" => %{"w" => 6, "h" => 6},
      "targets" => targets,
      "fieldConfig" => %{"defaults" => %{"unit" => "short"}, "overrides" => []},
      "options" => %{"reduceOptions" => %{"calcs" => ["lastNotNull"]}, "graphMode" => "none"}
    }

  defp state(title, targets, w),
    do: %{
      "type" => "state-timeline",
      "title" => title,
      "datasource" => hd(targets)["datasource"],
      "gridPos" => %{"w" => w, "h" => 6},
      "targets" => targets,
      "fieldConfig" => %{
        "defaults" => %{
          "unit" => "short",
          "color" => %{"mode" => "thresholds"},
          "thresholds" => %{
            "mode" => "absolute",
            "steps" => [%{"color" => "green", "value" => nil}]
          }
        },
        "overrides" => []
      },
      "options" => %{"showValue" => "never", "mergeValues" => true}
    }

  defp table(title, targets, unit),
    do: %{
      "type" => "table",
      "title" => title,
      "datasource" => hd(targets)["datasource"],
      "gridPos" => %{"w" => 12, "h" => 8},
      "targets" => targets,
      "fieldConfig" => %{"defaults" => %{"unit" => unit}, "overrides" => []},
      "transformations" => [
        %{"id" => "organize", "options" => %{"excludeByName" => %{"Time" => true}}}
      ]
    }

  defp logs(title, targets, w \\ 12, h \\ 8),
    do: %{
      "type" => "logs",
      "title" => title,
      "datasource" => hd(targets)["datasource"],
      "gridPos" => %{"w" => w, "h" => h},
      "targets" => targets,
      "options" => %{"showTime" => true, "wrapLogMessage" => true, "sortOrder" => "Descending"}
    }

  # Grafana Live push (26 §17.3): one streaming panel per live metric, on the node dashboard
  defp live_panels(%{live: %{stream: stream, metrics: metrics}}) when metrics != [] do
    live = %{"type" => "datasource", "uid" => "grafana"}

    for name <- metrics do
      measurement = Compile.sanitize(name)

      %{
        "type" => "timeseries",
        "title" => "Live: " <> name,
        "datasource" => live,
        "gridPos" => %{"w" => 12, "h" => 8},
        "targets" => [
          %{
            "refId" => "A",
            "datasource" => live,
            "queryType" => "measurements",
            "channel" => "stream/#{stream}/#{measurement}"
          }
        ],
        "fieldConfig" => %{"defaults" => %{"unit" => "short"}, "overrides" => []}
      }
    end
  end

  defp live_panels(_ctx), do: []

  defp monitor_var(ctx, multi?),
    do: %{
      "name" => "monitor",
      "label" => "Node",
      "type" => "query",
      "datasource" => ds(ctx, :prom),
      "definition" => "label_values(#{up()}, monitor)",
      "query" => "label_values(#{up()}, monitor)",
      "refresh" => 2,
      "sort" => 1,
      "multi" => multi?,
      "includeAll" => true,
      "allValue" => ".*",
      "current" => %{}
    }

  defp service_var(ctx),
    do:
      label_var(
        ctx,
        "service",
        "Service",
        ~s|label_values(#{rw_cpu()}{job="railway"}, railway_service)|
      )

  defp script_var(ctx),
    do:
      label_var(
        ctx,
        "script",
        "Worker",
        ~s|label_values(#{cf_requests()}{job="cloudflare"}, cloudflare_script)|
      )

  defp label_var(ctx, name, label, query),
    do: %{
      "name" => name,
      "label" => label,
      "type" => "query",
      "datasource" => ds(ctx, :prom),
      "definition" => query,
      "query" => query,
      "refresh" => 2,
      "sort" => 1,
      "multi" => false,
      "includeAll" => false,
      "current" => %{}
    }

  defp target_var(ctx, metric),
    do: %{
      "name" => "target",
      "label" => "Target",
      "type" => "query",
      "datasource" => ds(ctx, :prom),
      "definition" => "label_values(#{metric}, target)",
      "query" => "label_values(#{metric}, target)",
      "refresh" => 2,
      "sort" => 1,
      "multi" => true,
      "includeAll" => true,
      "allValue" => ".*",
      "current" => %{}
    }

  defp annotations,
    do: [
      %{
        "builtIn" => 1,
        "datasource" => %{"type" => "grafana", "uid" => "-- Grafana --"},
        "enable" => true,
        "hide" => true,
        "iconColor" => "rgba(0, 211, 255, 1)",
        "name" => "Annotations & Alerts",
        "type" => "dashboard"
      },
      %{
        "datasource" => %{"type" => "grafana", "uid" => "-- Grafana --"},
        "enable" => true,
        "iconColor" => "purple",
        "name" => "Ket",
        "target" => %{"type" => "tags", "tags" => ["ket"], "matchAny" => false, "limit" => 100}
      }
    ]

  defp links(nil, _page), do: [dashboards_link()]

  defp links(links, page) do
    case links[page] do
      nil ->
        [dashboards_link()]

      url ->
        [
          dashboards_link(),
          %{
            "title" => "Open in Ket",
            "type" => "link",
            "url" => url,
            "targetBlank" => true,
            "icon" => "external link"
          }
        ]
    end
  end

  defp dashboards_link,
    do: %{
      "title" => "Ket dashboards",
      "type" => "dashboards",
      "tags" => ["ket", "generated"],
      "asDropdown" => true,
      "includeVars" => true,
      "keepTime" => true
    }

  @doc false
  # 24-column rows from each panel's width and height, ids from 1
  def layout(panels) do
    {out, _} =
      panels
      |> Enum.with_index(1)
      |> Enum.map_reduce({0, 0, 0}, fn {p, id}, {x, y, row_h} ->
        %{"w" => w, "h" => h} = p["gridPos"]
        {x, y, row_h} = if x + w > 24, do: {0, y + row_h, 0}, else: {x, y, row_h}

        {Map.merge(p, %{"id" => id, "gridPos" => %{"x" => x, "y" => y, "w" => w, "h" => h}}),
         {x + w, y, max(row_h, h)}}
      end)

    out
  end
end
