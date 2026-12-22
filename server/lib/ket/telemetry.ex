defmodule Ket.Telemetry do
  @moduledoc """
  Ket's own metrics (08 §8.1): `Telemetry.Metrics` definitions (`metrics/0`) collected by Peep (named
  `:ket_metrics`) and served as Prometheus text at `GET :9090/metrics` (`KetWeb.Admin`, `export/0`). VM memory and run
  queue come from `telemetry_poller`'s default poller; on a `jobs` node a second poller emits the Oban queue depth
  every 10 s.

  Labels follow the 08 §8.1 cardinality rules: never `env_id`, user, key or event names; only `op`, `table`,
  `queue`, `pool`, `reason`, `status` and similar bounded sets. Per-env numbers live in ClickHouse.
  """
  use Boundary, deps: [Ket.Config, Ket.Jobs, Ket.Repo], exports: []

  import Ecto.Query, only: [from: 2]
  import Telemetry.Metrics

  alias Ket.Telemetry.Otel

  @name :ket_metrics

  @doc "Peep and the node stats poller (the Oban depth poller is `poller_specs/1`, started once the roles are known)."
  def child_specs(_boot) do
    node =
      {:telemetry_poller,
       name: :ket_node_poller, period: 15_000, measurements: [{__MODULE__, :node_stats, []}]}

    [{Peep, name: @name, metrics: metrics()}, node]
  end

  @doc "The Oban depth poller on a `jobs` node with an app DB (after the roles are known, 27 §13)."
  def poller_specs(boot) do
    if :jobs in Keyword.get(boot, :roles, []) and boot[:app_db_url],
      do: [
        {:telemetry_poller,
         name: :ket_oban_poller, period: 10_000, measurements: [{__MODULE__, :oban_depth, []}]}
      ],
      else: []
  end

  @doc "Attaches the trace instrumentation when `KET_TELEMETRY_OTLP_ENDPOINT` is set (`Ket.Telemetry.Otel`)."
  defdelegate setup_tracing(), to: Otel, as: :setup

  @doc "Ket's own trace export settings, credentials redacted (`admin.telemetry`)."
  defdelegate tracing_info(), to: Otel, as: :info

  @doc """
  Every metric family on this node as `%{name, type, series, value}` (Prometheus name; `value` sums the series of a
  counter or gauge, `count`/`sum` replace it for a histogram), sorted by name; `prefix` filters by name start.
  """
  @spec snapshot(String.t()) :: [map()]
  def snapshot(prefix \\ "") do
    case Peep.get_all_metrics(@name) do
      nil ->
        []

      metrics ->
        for {metric, by_tags} <- metrics,
            name = prom_name(metric.name),
            String.starts_with?(name, prefix) do
          family(metric, name, Map.values(by_tags))
        end
        |> Enum.sort_by(& &1.name)
    end
  end

  @doc """
  Every metric of this node with its tag sets, the source `Ket.Krm.SelfReport` reads (26 §10.3), so the self-monitor
  and `/metrics` agree: `[{name, type, [{tags, value}]}]` with the dotted `name` (`"ket.ingest.wal.bytes"`) and
  `type` `:counter`, `:gauge` or `:histogram` (a histogram's value is Peep's bucket map: upper bound string =>
  count, plus `:sum` and `:infinity`). Empty when Peep does not run.
  """
  @spec all() :: [{String.t(), :counter | :gauge | :histogram, [{map(), term()}]}]
  def all do
    case Peep.get_all_metrics(@name) do
      nil ->
        []

      metrics ->
        for {metric, by_tags} <- metrics,
            do:
              {Enum.map_join(metric.name, ".", &to_string/1), type(metric), Map.to_list(by_tags)}
    end
  end

  defp type(%Telemetry.Metrics.Distribution{}), do: :histogram
  defp type(%Telemetry.Metrics.LastValue{}), do: :gauge
  defp type(_counter_or_sum), do: :counter

  @doc "The Prometheus name Peep exports for a metric name path (`[:ket, :op, :calls, :total]` → `ket_op_calls_total`)."
  def prom_name(path), do: Enum.map_join(path, "_", &to_string/1)

  defp family(%Telemetry.Metrics.Distribution{}, name, series) do
    {count, sum} =
      Enum.reduce(series, {0, 0}, fn buckets, {c, s} ->
        n = buckets |> Map.delete(:sum) |> Map.values() |> Enum.sum()
        {c + n, s + Map.get(buckets, :sum, 0)}
      end)

    %{name: name, type: "histogram", series: length(series), count: count, sum: sum}
  end

  defp family(metric, name, series) do
    type = if match?(%Telemetry.Metrics.LastValue{}, metric), do: "gauge", else: "counter"
    value = series |> Enum.filter(&is_number/1) |> Enum.sum()
    %{name: name, type: type, series: length(series), value: value}
  end

  @doc false
  # poller measurement on every node: build info, the WAL cap, free space of the WAL and data volumes (KetDiskLow)
  def node_stats do
    :telemetry.execute([:ket, :build], %{info: 1}, %{
      version: to_string(Application.spec(:ket, :vsn) || "0.0.0"),
      otp: System.otp_release()
    })

    ingest = Application.get_env(:ket, :ingest, [])
    boot = Application.get_env(:ket, :boot, [])

    if max = ingest[:wal_max_bytes],
      do: :telemetry.execute([:ket, :ingest, :wal, :limit], %{max_bytes: max}, %{})

    for {volume, dir} <- [wal: ingest[:wal_dir], data: boot[:data_dir]],
        is_binary(dir),
        ratio = free_ratio(dir),
        ratio != nil,
        do: :telemetry.execute([:ket, :node, :disk], %{free_ratio: ratio}, %{volume: volume})

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  # disksup (os_mon) answers for the mount holding `dir`; nil where os_mon does not run
  defp free_ratio(dir) do
    case :disksup.get_disk_info(String.to_charlist(dir)) do
      [{_id, total_kib, avail_kib, _capacity}] when total_kib > 0 -> avail_kib / total_kib
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  @doc false
  def http_tags(%{conn: %Plug.Conn{} = conn}),
    do: %{route: route(conn.path_info), status_class: status_class(conn.status)}

  def http_tags(_meta), do: %{route: "other", status_class: "5xx"}

  # bounded route groups of both listeners (08 §8.1: never raw paths)
  @routes %{
    "i" => "ingest",
    "f" => "flags",
    "ofrep" => "flags",
    "c" => "computed",
    "otlp" => "otlp",
    "logpush" => "logpush",
    "ai" => "ai",
    "api" => "api",
    "mcp" => "mcp",
    "oauth" => "mcp",
    ".well-known" => "mcp",
    "u" => "ui",
    "p" => "ui",
    "l" => "ui",
    "r" => "ui",
    "_ket" => "ket",
    "metrics" => "admin",
    "_health" => "admin",
    "_admin" => "admin"
  }

  defp route([top | rest]) do
    cond do
      Map.has_key?(@routes, top) -> @routes[top]
      match?([_ | _], rest) and String.ends_with?(hd(rest), ".git") -> "git"
      true -> "other"
    end
  end

  defp route([]), do: "other"

  defp status_class(s) when is_integer(s), do: "#{div(s, 100)}xx"
  defp status_class(_), do: "5xx"

  @doc false
  def queue_tags(meta), do: %{queue: to_string(meta[:queue] || meta.job.queue)}

  @doc "Prometheus text exposition of every metric (empty when Peep does not run)."
  @spec export() :: iodata()
  def export do
    case Peep.get_all_metrics(@name) do
      nil -> ""
      metrics -> Peep.Prometheus.export(metrics)
    end
  end

  @doc """
  The sum of every tag set of numeric metric `name` (`"ket.ch.insert.errors.total"`) on this node: counters and
  last values (alert node metrics, 12 §4.2); 0 when Peep does not run or the metric has no value yet.
  """
  @spec sum(String.t()) :: number()
  def sum(name) do
    path = name |> String.split(".") |> Enum.map(&String.to_existing_atom/1)

    case Peep.get_all_metrics(@name) do
      nil ->
        0

      metrics ->
        for {%{name: ^path}, by_tags} <- metrics,
            {_tags, v} <- by_tags,
            is_number(v),
            reduce: 0 do
          acc -> acc + v
        end
    end
  rescue
    _ -> 0
  catch
    :exit, _ -> 0
  end

  @doc false
  # poller measurement: available jobs per configured queue (0 included, so a drained queue does not stay stale)
  def oban_depth do
    queues = Oban.config(Ket.Jobs.name()).queues |> Keyword.keys() |> Enum.map(&to_string/1)

    counts =
      Map.new(
        Ket.Repo.all(
          from j in Oban.Job,
            where: j.state == "available",
            group_by: j.queue,
            select: {j.queue, count(j.id)}
        )
      )

    for q <- queues,
        do:
          :telemetry.execute([:ket, :oban, :queue], %{depth: Map.get(counts, q, 0)}, %{queue: q})

    :ok
  rescue
    # a raising measurement is removed by the poller: the app DB may be away for a while
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc "The metric definitions."
  def metrics do
    ms = {:native, :millisecond}

    [
      # Ops (01 §9.3)
      counter("ket.op.calls.total", event_name: [:ket, :op, :stop], tags: [:op, :ok]),
      distribution("ket.op.duration.ms",
        event_name: [:ket, :op, :stop],
        measurement: :duration,
        unit: ms,
        tags: [:op]
      ),
      # app API deprecations (08 §3.2)
      counter("ket.api.deprecated_calls.total",
        event_name: [:ket, :api, :deprecated_call],
        tags: [:op]
      ),
      # ingest (02 §6)
      sum("ket.ingest.batcher.rows.total",
        event_name: [:ket, :ingest, :batcher, :insert],
        measurement: :rows,
        tags: [:table, :result]
      ),
      counter("ket.ch.insert.errors.total",
        event_name: [:ket, :ingest, :batcher, :insert],
        keep: &(&1[:result] == :error),
        tags: [:table]
      ),
      sum("ket.ingest.batcher.dropped.rows.total",
        event_name: [:ket, :ingest, :batcher, :dropped],
        measurement: :rows,
        tags: [:table, :reason]
      ),
      last_value("ket.ingest.wal.bytes",
        event_name: [:ket, :ingest, :wal, :commit],
        measurement: :backlog_bytes
      ),
      distribution("ket.ingest.wal.commit.duration.ms",
        event_name: [:ket, :ingest, :wal, :commit],
        measurement: :duration,
        unit: ms
      ),
      counter("ket.ingest.wal.corrupt.total", event_name: [:ket, :ingest, :wal, :corrupt]),
      counter("ket.ingest.wal.budget_exceeded.total",
        event_name: [:ket, :ingest, :wal, :budget_exceeded],
        tags: [:consumer]
      ),
      counter("ket.ingest.tail.slow_consumer.total",
        event_name: [:ket, :ingest, :tail, :slow_consumer]
      ),
      # request analysis (13 §16.4): every tail decision by outcome and reason (no env label, see above)
      counter("ket.trace.decisions.total",
        event_name: [:ket, :trace, :decision],
        tags: [:decision, :reason]
      ),
      # a kept trace the store did not write (13 §20.3): `wal` (the WAL above 50 %), `append` (the WAL refused it)
      sum("ket.trace.write_dropped.total",
        event_name: [:ket, :trace, :write_dropped],
        measurement: :count,
        tags: [:reason]
      ),
      # a kept trace past 256 KiB encoded, cut down to fit (13 §20.2)
      counter("ket.trace.truncated.total", event_name: [:ket, :trace, :truncated]),
      # a trace expression that failed or hit the step limit at runtime (13 §16.3)
      counter("ket.trace.expr_errors.total", event_name: [:ket, :trace, :expr_error]),
      # a `Forwarded`/`X-Forwarded-For` walk ended at an `unknown` or obfuscated node (12 §3.3)
      counter("ket.proxy.unknown_client.total",
        event_name: [:ket, :proxy, :unknown_client],
        tags: [:header]
      ),
      sum("ket.ingest.warnings.overflow.total",
        event_name: [:ket, :ingest, :warnings, :overflow],
        measurement: :count
      ),
      sum("ket.compliance.consent.dropped.total",
        event_name: [:ket, :compliance, :consent, :dropped],
        measurement: :count,
        tags: [:purpose]
      ),
      # 06 §5.4.2 `ket_compliance_pii_findings_total` (per detector and context; env ids would be unbounded tags)
      sum("ket.compliance.pii.findings.total",
        event_name: [:ket, :compliance, :pii, :findings],
        measurement: :count,
        tags: [:detector, :context]
      ),
      sum("ket.identity.token_invalid.total",
        event_name: [:ket, :identity, :token_invalid],
        measurement: :count,
        tags: [:reason]
      ),
      sum("ket.identity.shed.total", event_name: [:ket, :identity, :shed], measurement: :count),
      # R-19: a key whose stored grant list is malformed loads as no permission (01 §4.5)
      sum("ket.keys.invalid_grants.total",
        event_name: [:ket, :keys, :invalid_grants],
        measurement: :count
      ),
      # crashes (06 §2.3)
      sum("ket.crashes.items_dropped.total",
        event_name: [:ket, :crashes, :items_dropped],
        measurement: :count,
        tags: [:reason]
      ),
      last_value("ket.crashes.spool.bytes",
        event_name: [:ket, :crashes, :spool],
        measurement: :bytes
      ),
      last_value("ket.crashes.spool.files",
        event_name: [:ket, :crashes, :spool],
        measurement: :files
      ),
      # analytics write freeze (11 §10.5): observe rows dropped past the frozen buffer
      sum("ket.analytics.frozen.dropped.total",
        event_name: [:ket, :analytics, :frozen, :dropped],
        measurement: :rows,
        tags: [:table]
      ),
      # per-env OTLP export (12 §6.3): items sent and dropped per signal
      sum("ket.otlp.export.sent.total",
        event_name: [:ket, :otlp, :export, :sent],
        measurement: :items,
        tags: [:signal]
      ),
      sum("ket.otlp.export.dropped.total",
        event_name: [:ket, :otlp, :export, :dropped],
        measurement: :items,
        tags: [:signal, :reason]
      ),
      # collector forwarding (21 §5.2): items sent and dropped per signal, and how far a destination is behind
      sum("ket.otel.forward.sent.total",
        event_name: [:ket, :otel, :forward, :sent],
        measurement: :items,
        tags: [:signal]
      ),
      sum("ket.otel.forward.dropped.total",
        event_name: [:ket, :otel, :forward, :dropped],
        measurement: :items,
        tags: [:signal, :reason]
      ),
      # not sent on because it already went through this environment (21 §5.2)
      sum("ket.otel.forward.looped.total",
        event_name: [:ket, :otel, :forward, :looped],
        measurement: :items,
        tags: [:signal]
      ),
      last_value("ket.otel.forward.lag.seconds",
        event_name: [:ket, :otel, :forward, :lag],
        measurement: :seconds,
        tags: [:destination]
      ),
      # scripts (03)
      # durable hooks (03 §10.1): ket_scripts_hook_dropped_total{env}, spills and the hook WAL consumer's lag
      sum("ket.scripts.hook.dropped.total",
        event_name: [:ket, :scripts, :hook, :dropped],
        measurement: :count,
        tags: [:env, :reason]
      ),
      sum("ket.scripts.durable.enqueued.total",
        event_name: [:ket, :scripts, :durable, :enqueued],
        measurement: :count,
        tags: [:queue]
      ),
      sum("ket.scripts.wal_consumer.spilled.total",
        event_name: [:ket, :scripts, :wal_consumer, :spill],
        measurement: :count
      ),
      counter("ket.scripts.wal_consumer.lost.total",
        event_name: [:ket, :scripts, :wal_consumer, :lost]
      ),
      last_value("ket.scripts.wal_consumer.lag.bytes",
        event_name: [:ket, :scripts, :wal_consumer, :lag],
        measurement: :bytes
      ),
      last_value("ket.scripts.wal_consumer.lag.ms",
        event_name: [:ket, :scripts, :wal_consumer, :lag],
        measurement: :ms
      ),
      last_value("ket.scripts.wal_consumer.inflight",
        event_name: [:ket, :scripts, :wal_consumer, :lag],
        measurement: :inflight
      ),
      # 03 §13: module atoms of Elixir hook versions are never reclaimed (warns at 50 % of the table)
      last_value("ket.scripts.elixir.atoms",
        event_name: [:ket, :scripts, :elixir, :atoms],
        measurement: :count
      ),
      distribution("ket.scripts.invoke.duration.ms",
        event_name: [:ket, :scripts, :invoke, :stop],
        measurement: :duration,
        unit: ms,
        tags: [:pool, :status]
      ),
      # scratch runs (03 §22): ket_scripts_scratch_runs_total{outcome}
      counter("ket.scripts.scratch.runs.total",
        event_name: [:ket, :scripts, :scratch, :run],
        tags: [:outcome]
      ),
      # workerd processes and in-flight calls per pool and state, open breakers (`Ket.Scripts.Runtime.emit_stats/0`)
      last_value("ket.workerd.processes",
        event_name: [:ket, :workerd, :procs],
        measurement: :count,
        tags: [:pool, :state]
      ),
      last_value("ket.workerd.inflight",
        event_name: [:ket, :workerd, :procs],
        measurement: :inflight,
        tags: [:pool, :state]
      ),
      last_value("ket.scripts.breakers.open",
        event_name: [:ket, :scripts, :breakers],
        measurement: :open
      ),
      counter("ket.scripts.process.restarts.total",
        event_name: [:ket, :scripts, :proc, :down],
        tags: [:pool]
      ),
      counter("ket.scripts.watchdog.kills.total",
        event_name: [:ket, :scripts, :watchdog, :kill],
        tags: [:pool]
      ),
      distribution("ket.bridge.call.duration.ms",
        event_name: [:ket, :scripts, :bridge, :call, :stop],
        measurement: :duration,
        unit: ms,
        tags: [:op, :status]
      ),
      counter("ket.scripts.dead_letter.total", event_name: [:ket, :scripts, :dead_letter]),
      # 03 §9.5: CanaryMonitor verdicts (outcome: rolled_back, stepped, promoted)
      counter("ket.scripts.canary.total",
        event_name: [:ket, :scripts, :canary],
        tags: [:outcome]
      ),
      # 03 §14.2: per-invocation outcomes (class: request, post_ack, background, durable)
      counter("ket.scripts.invocations.total",
        event_name: [:ket, :scripts, :dispatch],
        tags: [:class, :status]
      ),
      # 03 §6.4: hook output cache lookups (outcome: hit, miss, bypass)
      counter("ket.scripts.hook_cache.total",
        event_name: [:ket, :scripts, :hook_cache],
        tags: [:outcome]
      ),
      counter("ket.scripts.shed.total",
        event_name: [:ket, :scripts, :dispatch],
        keep: &(&1.status == :shed)
      ),
      distribution("ket.scripts.dispatch.duration.ms",
        event_name: [:ket, :scripts, :dispatch],
        measurement: :duration_us,
        unit: {:microsecond, :millisecond},
        tags: [:class]
      ),
      sum("ket.scripts.observe.dropped.rows.total",
        event_name: [:ket, :scripts, :observe, :dropped],
        measurement: :rows,
        tags: [:table, :reason]
      ),
      counter("ket.scripts.observe.flush.total",
        event_name: [:ket, :scripts, :observe, :flush],
        tags: [:table, :result]
      ),
      # webhooks, computed streams
      counter("ket.webhooks.incoming.rejected.total",
        event_name: [:ket, :webhooks, :incoming, :rejected],
        tags: [:reason]
      ),
      sum("ket.computed.stream.pushes.total",
        event_name: [:ket, :computed, :stream, :push],
        measurement: :count
      ),
      # batch exports (02 §12.1)
      counter("ket.exports.runs.total",
        event_name: [:ket, :exports, :run, :finish],
        tags: [:status, :kind]
      ),
      sum("ket.exports.rows.total",
        event_name: [:ket, :exports, :run, :finish],
        measurement: :rows,
        tags: [:kind]
      ),
      distribution("ket.exports.run.duration.ms",
        event_name: [:ket, :exports, :run, :finish],
        measurement: :duration_ms,
        tags: [:status, :kind]
      ),
      # backups (13 §7.5): KetBackupStale reads the first
      last_value("ket.backup.last_success_timestamp_seconds",
        event_name: [:ket, :backup, :finish],
        measurement: :last_success_ts,
        tags: [:plan],
        keep: & &1.ok
      ),
      distribution("ket.backup.duration_seconds",
        event_name: [:ket, :backup, :finish],
        measurement: :duration_s,
        tags: [:status]
      ),
      last_value("ket.backup.bytes",
        event_name: [:ket, :backup, :bytes],
        measurement: :bytes,
        tags: [:kind]
      ),
      # 1 while a restore runs on this node (13 §7.5)
      last_value("ket.restore.running",
        event_name: [:ket, :restore, :state],
        measurement: :running
      ),
      # HTTP, both listeners (08 §8.1 `ket_api_request_duration_ms`, `ket_ingest_request_duration_ms`): Bandit's
      # request span; `route` is a bounded group (`http_tags/1`), never the path
      counter("ket.http.requests.total",
        event_name: [:bandit, :request, :stop],
        tag_values: &__MODULE__.http_tags/1,
        tags: [:route, :status_class]
      ),
      distribution("ket.http.request.duration.ms",
        event_name: [:bandit, :request, :stop],
        measurement: :duration,
        unit: ms,
        tag_values: &__MODULE__.http_tags/1,
        tags: [:route]
      ),
      distribution("ket.ingest.request.duration.ms",
        event_name: [:bandit, :request, :stop],
        measurement: :duration,
        unit: ms,
        keep: &match?(%{conn: %Plug.Conn{path_info: ["i" | _]}}, &1)
      ),
      distribution("ket.api.request.duration.ms",
        event_name: [:bandit, :request, :stop],
        measurement: :duration,
        unit: ms,
        keep: &match?(%{conn: %Plug.Conn{path_info: ["api" | _]}}, &1)
      ),
      # AI proxy (04): per request outcome and api type (never provider ids, models or keys)
      counter("ket.ai.requests.total",
        event_name: [:ket, :ai, :request],
        tag_values: &%{status: to_string(&1[:status] || :ok), api_type: to_string(&1[:api_type])},
        tags: [:status, :api_type]
      ),
      distribution("ket.ai.proxy.overhead.ms",
        event_name: [:ket, :ai, :request],
        measurement: &((&1[:overhead_us] || 0) / 1000)
      ),
      distribution("ket.ai.request.duration.ms",
        event_name: [:ket, :ai, :request],
        measurement: &((&1[:duration_us] || 0) / 1000)
      ),
      # app DB (Ecto): query and pool wait time, one family per adapter (the repos' telemetry prefixes differ)
      distribution("ket.repo.pg.query.duration.ms",
        event_name: [:ket, :repo, :pg, :query],
        measurement: :total_time,
        unit: ms
      ),
      distribution("ket.repo.pg.queue.duration.ms",
        event_name: [:ket, :repo, :pg, :query],
        measurement: &(&1[:queue_time] || 0),
        unit: ms
      ),
      distribution("ket.repo.lite.query.duration.ms",
        event_name: [:ket, :repo, :lite, :query],
        measurement: :total_time,
        unit: ms
      ),
      distribution("ket.repo.lite.queue.duration.ms",
        event_name: [:ket, :repo, :lite, :query],
        measurement: &(&1[:queue_time] || 0),
        unit: ms
      ),
      # Oban jobs (08 §8.1 `ket_oban_job_latency_ms`: time from scheduled to started)
      distribution("ket.oban.job.latency.ms",
        event_name: [:oban, :job, :stop],
        measurement: :queue_time,
        unit: ms,
        tag_values: &__MODULE__.queue_tags/1,
        tags: [:queue]
      ),
      distribution("ket.oban.job.duration.ms",
        event_name: [:oban, :job, :stop],
        measurement: :duration,
        unit: ms,
        tag_values: &__MODULE__.queue_tags/1,
        tags: [:queue]
      ),
      counter("ket.oban.job.failures.total",
        event_name: [:oban, :job, :exception],
        tag_values: &__MODULE__.queue_tags/1,
        tags: [:queue]
      ),
      # node (node_stats/0)
      last_value("ket.build.info",
        event_name: [:ket, :build],
        measurement: :info,
        tags: [:version, :otp]
      ),
      last_value("ket.ingest.wal.max.bytes",
        event_name: [:ket, :ingest, :wal, :limit],
        measurement: :max_bytes
      ),
      last_value("ket.node.disk.free.ratio",
        event_name: [:ket, :node, :disk],
        measurement: :free_ratio,
        tags: [:volume]
      ),
      # jobs and VM
      last_value("ket.oban.queue.depth",
        event_name: [:ket, :oban, :queue],
        measurement: :depth,
        tags: [:queue]
      ),
      last_value("ket.vm.memory.bytes", event_name: [:vm, :memory], measurement: :total),
      last_value("ket.vm.run_queue",
        event_name: [:vm, :total_run_queue_lengths],
        measurement: :total
      ),
      last_value("ket.vm.memory.processes.bytes",
        event_name: [:vm, :memory],
        measurement: :processes
      ),
      last_value("ket.vm.memory.binary.bytes", event_name: [:vm, :memory], measurement: :binary),
      last_value("ket.vm.memory.ets.bytes", event_name: [:vm, :memory], measurement: :ets),
      last_value("ket.vm.memory.atom.bytes", event_name: [:vm, :memory], measurement: :atom),
      last_value("ket.vm.memory.code.bytes", event_name: [:vm, :memory], measurement: :code),
      last_value("ket.vm.process.count",
        event_name: [:vm, :system_counts],
        measurement: :process_count
      ),
      last_value("ket.vm.port.count",
        event_name: [:vm, :system_counts],
        measurement: :port_count
      ),
      last_value("ket.vm.atom.count", event_name: [:vm, :system_counts], measurement: :atom_count)
    ]
  end
end
