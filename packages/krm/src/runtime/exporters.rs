//! Exporter endpoints: the metrics of the usual client libraries under the names of 26 §6.2. Anything else on the
//! endpoint is left out; collecting a whole endpoint is what `scrape` is for (§7.2).

use std::collections::BTreeMap;

use super::{Reading, http};
use crate::collect::CollectError;
use crate::config::runtimes::Runtime;
use crate::custom::promtext::{self, Line};

const ACCEPT: &str = "text/plain;version=0.0.4, application/openmetrics-text;version=1.0.0;q=0.5, */*;q=0.1";

/// One exporter name and the metric it becomes.
struct Rule {
    /// Full name, or `*suffix` for libraries with a configurable prefix.
    from: &'static str,
    to: &'static str,
    scale: f64,
    /// Label of our metric ← the first of these labels the line has.
    label: Option<(&'static str, &'static [&'static str])>,
    /// A second label, or a fixed one (`=value`).
    also: Option<(&'static str, &'static [&'static str])>,
}

const fn r(from: &'static str, to: &'static str) -> Rule {
    Rule { from, to, scale: 1.0, label: None, also: None }
}

impl Rule {
    const fn by(self, key: &'static str, from: &'static [&'static str]) -> Self {
        Rule { label: Some((key, from)), ..self }
    }
    const fn and(self, key: &'static str, from: &'static [&'static str]) -> Self {
        Rule { also: Some((key, from)), ..self }
    }
    const fn scaled(self, scale: f64) -> Self {
        Rule { scale, ..self }
    }

    fn matches(&self, name: &str) -> bool {
        match self.from.strip_prefix('*') {
            Some(suffix) => name.strip_suffix(suffix).is_some_and(|p| p.is_empty() || p.ends_with('_')),
            None => self.from == name,
        }
    }
}

const POOL: &[&str] = &["id", "pool", "jvm_memory_pool_name"];
const AREA: &[&str] = &["area", "jvm_memory_type"];
const GC: &[&str] = &["gc", "jvm_gc_name"];
const TYPE: &str = "jvm.memory.type";
const POOL_NAME: &str = "jvm.memory.pool.name";

/// Micrometer, the Prometheus Java client (`simpleclient_hotspot` and `prometheus-metrics-instrumentation-jvm`, which
/// the JMX exporter bundles) and OpenTelemetry's exporter.
const JAVA: &[Rule] = &[
    r("jvm_memory_used_bytes", "jvm.memory.used").by(POOL_NAME, POOL).and(TYPE, AREA),
    r("jvm_memory_committed_bytes", "jvm.memory.committed").by(POOL_NAME, POOL).and(TYPE, AREA),
    r("jvm_memory_max_bytes", "jvm.memory.limit").by(POOL_NAME, POOL).and(TYPE, AREA),
    r("jvm_memory_limit_bytes", "jvm.memory.limit").by(POOL_NAME, POOL).and(TYPE, AREA),
    r("jvm_memory_pool_used_bytes", "jvm.memory.used").by(POOL_NAME, POOL),
    r("jvm_memory_pool_committed_bytes", "jvm.memory.committed").by(POOL_NAME, POOL),
    r("jvm_memory_pool_max_bytes", "jvm.memory.limit").by(POOL_NAME, POOL),
    r("jvm_memory_pool_bytes_used", "jvm.memory.used").by(POOL_NAME, POOL),
    r("jvm_memory_pool_bytes_committed", "jvm.memory.committed").by(POOL_NAME, POOL),
    r("jvm_memory_pool_bytes_max", "jvm.memory.limit").by(POOL_NAME, POOL),
    r("jvm_memory_bytes_used", "jvm.memory.used").and(TYPE, AREA),
    r("jvm_memory_bytes_committed", "jvm.memory.committed").and(TYPE, AREA),
    r("jvm_memory_bytes_max", "jvm.memory.limit").and(TYPE, AREA),
    r("jvm_gc_pause_seconds_sum", "jvm.gc.duration").by("jvm.gc.name", GC),
    r("jvm_gc_pause_seconds_count", "jvm.gc.collections").by("jvm.gc.name", GC),
    r("jvm_gc_collection_seconds_sum", "jvm.gc.duration").by("jvm.gc.name", GC),
    r("jvm_gc_collection_seconds_count", "jvm.gc.collections").by("jvm.gc.name", GC),
    r("jvm_gc_duration_seconds_sum", "jvm.gc.duration").by("jvm.gc.name", GC),
    r("jvm_gc_duration_seconds_count", "jvm.gc.collections").by("jvm.gc.name", GC),
    r("jvm_threads_live_threads", "jvm.thread.count"),
    r("jvm_threads_current", "jvm.thread.count"),
    r("jvm_thread_count", "jvm.thread.count"),
    r("jvm_threads_daemon_threads", "jvm.thread.daemon.count"),
    r("jvm_threads_daemon", "jvm.thread.daemon.count"),
    r("jvm_threads_peak_threads", "jvm.thread.peak"),
    r("jvm_threads_peak", "jvm.thread.peak"),
    r("jvm_threads_started_threads_total", "jvm.thread.started"),
    r("jvm_threads_started_total", "jvm.thread.started"),
    r("jvm_classes_loaded_classes", "jvm.class.count"),
    r("jvm_classes_currently_loaded", "jvm.class.count"),
    r("jvm_class_count", "jvm.class.count"),
    r("jvm_classes_loaded_total", "jvm.class.loaded"),
    r("jvm_class_loaded_total", "jvm.class.loaded"),
    r("jvm_classes_unloaded_total", "jvm.class.unloaded"),
    r("jvm_classes_unloaded_classes_total", "jvm.class.unloaded"),
    r("jvm_class_unloaded_total", "jvm.class.unloaded"),
    r("jvm_compilation_time_ms_total", "jvm.compilation.duration").scaled(0.001),
    r("jvm_compilation_time_seconds_total", "jvm.compilation.duration"),
    r("process_cpu_usage", "jvm.cpu.recent_utilization"),
    r("jvm_cpu_recent_utilization_ratio", "jvm.cpu.recent_utilization"),
];

/// prom-client's default metrics.
const NODE: &[Rule] = &[
    r("*nodejs_heap_space_size_used_bytes", "v8js.memory.heap.used").by("v8js.heap.space.name", &["space"]),
    r("*nodejs_heap_space_size_total_bytes", "v8js.memory.heap.limit").by("v8js.heap.space.name", &["space"]),
    r("*nodejs_heap_size_used_bytes", "krm.runtime.memory.heap"),
    r("*nodejs_external_memory_bytes", "nodejs.memory.external"),
    r("*nodejs_eventloop_lag_p50_seconds", "nodejs.eventloop.delay.p50"),
    r("*nodejs_eventloop_lag_p99_seconds", "nodejs.eventloop.delay.p99"),
    r("*nodejs_eventloop_lag_mean_seconds", "nodejs.eventloop.delay.mean"),
    r("*nodejs_eventloop_lag_max_seconds", "nodejs.eventloop.delay.max"),
    r("*nodejs_eventloop_utilization", "nodejs.eventloop.utilization"),
    r("*nodejs_gc_duration_seconds_sum", "v8js.gc.duration").by("v8js.gc.type", &["kind"]),
    r("*nodejs_gc_duration_seconds_count", "v8js.gc.collections").by("v8js.gc.type", &["kind"]),
    r("*nodejs_active_handles_total", "nodejs.active_handles"),
    r("*nodejs_active_requests_total", "nodejs.active_requests"),
];

/// prometheus_client's platform and GC collectors.
const PYTHON: &[Rule] = &[
    r("python_gc_collections_total", "cpython.gc.collections").by("generation", &["generation"]),
    r("python_gc_objects_collected_total", "cpython.gc.collected_objects").by("generation", &["generation"]),
    r("python_gc_objects_uncollectable_total", "cpython.gc.uncollectable_objects").by("generation", &["generation"]),
];

/// client_golang's Go collector.
const GO: &[Rule] = &[
    r("go_goroutines", "go.goroutine.count"),
    r("go_memstats_heap_alloc_bytes", "go.memory.heap").and("state", &["=alloc"]),
    r("go_memstats_heap_inuse_bytes", "go.memory.heap").and("state", &["=inuse"]),
    r("go_memstats_heap_idle_bytes", "go.memory.heap").and("state", &["=idle"]),
    r("go_memstats_heap_released_bytes", "go.memory.heap").and("state", &["=released"]),
    r("go_memstats_stack_inuse_bytes", "go.memory.used").and("go.memory.type", &["=stack"]),
    r("go_memstats_alloc_bytes_total", "go.memory.allocated"),
    r("go_memstats_mallocs_total", "go.memory.allocations"),
    r("go_memstats_next_gc_bytes", "go.memory.gc.goal"),
    r("go_gc_duration_seconds", "go.gc.pause").by("quantile", &["quantile"]),
    r("go_gc_duration_seconds_sum", "go.gc.pause.duration"),
    r("go_gc_duration_seconds_count", "go.gc.count"),
    r("go_sched_gomaxprocs_threads", "go.processor.limit"),
];

/// PromEx (any prefix), `prometheus.erl` and `telemetry_metrics_prometheus` with `telemetry_poller`'s events. The last
/// two libraries name no unit; KRM reads memory as bytes.
const BEAM: &[Rule] = &[
    r("*beam_memory_allocated_bytes", "beam.memory.total"),
    r("*beam_memory_atom_total_bytes", "beam.memory").and("type", &["=atom"]),
    r("*beam_memory_binary_total_bytes", "beam.memory").and("type", &["=binary"]),
    r("*beam_memory_code_total_bytes", "beam.memory").and("type", &["=code"]),
    r("*beam_memory_ets_total_bytes", "beam.memory").and("type", &["=ets"]),
    r("*beam_memory_processes_total_bytes", "beam.memory").and("type", &["=processes"]),
    r("*beam_stats_run_queue_count", "beam.run_queue.length").by("scheduler", &["type"]),
    r("*beam_stats_reduction_count", "beam.reductions"),
    r("*beam_stats_gc_count", "beam.gc.count"),
    r("*beam_stats_gc_reclaimed_bytes", "beam.gc.reclaimed"),
    r("*beam_stats_port_io_byte_count", "beam.io").by("direction", &["type"]),
    r("*beam_stats_process_count", "beam.process.count"),
    r("*beam_stats_port_count", "beam.port.count"),
    r("*beam_stats_atom_count", "beam.atom.count"),
    r("*beam_stats_ets_count", "beam.ets.count"),
    r("*beam_system_process_limit_info", "beam.process.limit"),
    r("*beam_system_port_limit_info", "beam.port.limit"),
    r("*beam_system_atom_limit_info", "beam.atom.limit"),
    r("*beam_system_ets_limit_info", "beam.ets.limit"),
    r("erlang_vm_memory_bytes_total", "beam.memory.total"),
    r("erlang_vm_memory_system_bytes_total", "beam.memory").by("type", &["usage"]),
    r("erlang_vm_memory_processes_bytes_total", "beam.memory").and("type", &["=processes"]),
    r("erlang_vm_statistics_run_queues_length", "beam.run_queue.length"),
    r("erlang_vm_statistics_run_queues_length_total", "beam.run_queue.length"),
    r("erlang_vm_statistics_reductions_total", "beam.reductions"),
    r("erlang_vm_statistics_garbage_collection_number_of_gcs", "beam.gc.count"),
    r("erlang_vm_statistics_garbage_collection_bytes_reclaimed", "beam.gc.reclaimed"),
    r("erlang_vm_statistics_bytes_received_total", "beam.io").and("direction", &["=input"]),
    r("erlang_vm_statistics_bytes_output_total", "beam.io").and("direction", &["=output"]),
    r("erlang_vm_process_count", "beam.process.count"),
    r("erlang_vm_process_limit", "beam.process.limit"),
    r("erlang_vm_port_count", "beam.port.count"),
    r("erlang_vm_port_limit", "beam.port.limit"),
    r("erlang_vm_atom_count", "beam.atom.count"),
    r("erlang_vm_atom_limit", "beam.atom.limit"),
    r("erlang_vm_ets_tables", "beam.ets.count"),
    r("erlang_vm_ets_limit", "beam.ets.limit"),
    r("erlang_vm_schedulers_online", "beam.scheduler.count"),
    r("*vm_memory_total", "beam.memory.total"),
    r("*vm_memory_processes", "beam.memory").and("type", &["=processes"]),
    r("*vm_memory_binary", "beam.memory").and("type", &["=binary"]),
    r("*vm_memory_ets", "beam.memory").and("type", &["=ets"]),
    r("*vm_memory_atom", "beam.memory").and("type", &["=atom"]),
    r("*vm_memory_code", "beam.memory").and("type", &["=code"]),
    r("*vm_total_run_queue_lengths_total", "beam.run_queue.length"),
    r("*vm_system_counts_process_count", "beam.process.count"),
    r("*vm_system_counts_port_count", "beam.port.count"),
    r("*vm_system_counts_atom_count", "beam.atom.count"),
];

/// `prometheus_exporter`'s process collector and Yabeda's GC and Puma plugins (any prefix).
const RUBY: &[Rule] = &[
    r("*heap_live_slots", "ruby.heap.live_slots"),
    r("*heap_free_slots", "ruby.heap.free_slots"),
    r("*major_gc_ops_total", "ruby.gc.major.count"),
    r("*major_gc_count", "ruby.gc.major.count"),
    r("*minor_gc_ops_total", "ruby.gc.minor.count"),
    r("*minor_gc_count", "ruby.gc.minor.count"),
    r("*allocated_objects_total", "ruby.objects.allocated"),
    r("*total_allocated_objects", "ruby.objects.allocated"),
    r("gc_count", "ruby.gc.count"),
    r("*yjit_code_region_size", "ruby.yjit.code_size"),
    r("*yjit_code_region_size_bytes", "ruby.yjit.code_size"),
];

/// `php-fpm_exporter`, and OPcache exporters (their names differ only in the prefix).
const PHP: &[Rule] = &[
    r("phpfpm_active_processes", "php.fpm.processes").by("pool", &["pool"]).and("state", &["=active"]),
    r("phpfpm_idle_processes", "php.fpm.processes").by("pool", &["pool"]).and("state", &["=idle"]),
    r("phpfpm_max_active_processes", "php.fpm.processes.max_active").by("pool", &["pool"]),
    r("phpfpm_listen_queue", "php.fpm.listen_queue").by("pool", &["pool"]),
    r("phpfpm_max_listen_queue", "php.fpm.listen_queue.max").by("pool", &["pool"]),
    r("phpfpm_listen_queue_length", "php.fpm.listen_queue.limit").by("pool", &["pool"]),
    r("phpfpm_accepted_connections", "php.fpm.accepted_connections").by("pool", &["pool"]),
    r("phpfpm_max_children_reached", "php.fpm.max_children_reached").by("pool", &["pool"]),
    r("phpfpm_slow_requests", "php.fpm.slow_requests").by("pool", &["pool"]),
    r("phpfpm_start_since", "php.fpm.uptime").by("pool", &["pool"]),
    r("*opcache_used_memory_bytes", "php.opcache.memory").and("state", &["=used"]),
    r("*opcache_free_memory_bytes", "php.opcache.memory").and("state", &["=free"]),
    r("*opcache_wasted_memory_bytes", "php.opcache.memory").and("state", &["=wasted"]),
    r("*memory_usage_used_memory", "php.opcache.memory").and("state", &["=used"]),
    r("*memory_usage_free_memory", "php.opcache.memory").and("state", &["=free"]),
    r("*memory_usage_wasted_memory", "php.opcache.memory").and("state", &["=wasted"]),
    r("*opcache_hits_total", "php.opcache.hits"),
    r("*opcache_misses_total", "php.opcache.misses"),
    r("*opcache_statistics_hits", "php.opcache.hits"),
    r("*opcache_statistics_misses", "php.opcache.misses"),
];

fn rules(runtime: Runtime) -> &'static [Rule] {
    match runtime {
        Runtime::Java => JAVA,
        Runtime::Node => NODE,
        Runtime::Python => PYTHON,
        Runtime::Go => GO,
        Runtime::Beam => BEAM,
        Runtime::Ruby => RUBY,
        Runtime::Php => PHP,
        Runtime::Dotnet | Runtime::Bun | Runtime::Deno | Runtime::Other => &[],
    }
}

/// Whether a HotSpot memory pool is part of the heap, by its name.
fn pool_type(pool: &str) -> &'static str {
    let heap = ["Eden", "Survivor", "Old", "Tenured", "ZHeap", "ZGC", "Shenandoah", "Epsilon"];
    if heap.iter().any(|h| pool.contains(h)) { "heap" } else { "non_heap" }
}

pub async fn read(client: &http::Client, runtime: Runtime) -> Result<Reading, CollectError> {
    let body = client.get(client.url("/metrics"), ACCEPT).await?;
    map(runtime, promtext::lines(&String::from_utf8_lossy(&body)))
}

/// The runtime's metrics among `lines`. Lines that map to one series (a GC pause per cause, a worker per pid) are
/// summed.
pub fn map(runtime: Runtime, lines: impl Iterator<Item = Line>) -> Result<Reading, CollectError> {
    type Labels = Vec<(&'static str, String)>;
    let mut acc: BTreeMap<(&'static str, Labels), f64> = BTreeMap::new();
    // the one input of a computed metric that is none itself
    let mut go_sys = None;
    for l in lines.filter(|l| l.value.is_finite()) {
        if l.name == "go_memstats_sys_bytes" {
            go_sys = Some(l.value);
        }
        let Some(rule) = rules(runtime).iter().find(|r| r.matches(&l.name)) else { continue };
        let mut labels: Labels = [rule.label, rule.also]
            .into_iter()
            .flatten()
            .filter_map(|(key, from)| {
                let v = from.iter().find_map(|f| match f.strip_prefix('=') {
                    Some(fixed) => Some(fixed),
                    None => l.label(f),
                })?;
                Some((key, if v == "nonheap" { "non_heap" } else { v }.to_string()))
            })
            .collect();
        // the Java client's pools name no area
        if let [(POOL_NAME, pool)] = labels.as_slice() {
            labels.push((TYPE, pool_type(pool).into()));
        }
        *acc.entry((rule.to, labels)).or_default() += l.value * rule.scale;
    }
    let get = |acc: &BTreeMap<_, f64>, m: &'static str, labels: &[(&'static str, &str)]| {
        acc.get(&(m, labels.iter().map(|(k, v)| (*k, v.to_string())).collect::<Labels>())).copied()
    };
    match runtime {
        Runtime::Java => {
            // libraries that report pools also report areas: the pools are enough
            let pooled = |m: &str, acc: &BTreeMap<(&'static str, Labels), f64>| {
                acc.keys().any(|(n, l)| *n == m && l.iter().any(|(k, _)| *k == POOL_NAME))
            };
            for m in ["jvm.memory.used", "jvm.memory.committed", "jvm.memory.limit"] {
                if pooled(m, &acc) {
                    acc.retain(|(n, l), _| *n != m || l.iter().any(|(k, _)| *k == POOL_NAME));
                }
            }
            // -1 means no limit
            acc.retain(|(n, _), v| *n != "jvm.memory.limit" || *v > 0.0);
            let heap: f64 = acc
                .iter()
                .filter(|((n, l), _)| *n == "jvm.memory.used" && l.iter().any(|(k, v)| *k == TYPE && v == "heap"))
                .map(|(_, v)| *v)
                .sum();
            if heap > 0.0 {
                acc.insert(("krm.runtime.memory.heap", vec![]), heap);
            }
        }
        Runtime::Go => {
            if let (Some(sys), Some(released), Some(stack)) = (
                go_sys,
                get(&acc, "go.memory.heap", &[("state", "released")]),
                get(&acc, "go.memory.used", &[("go.memory.type", "stack")]),
            ) {
                let other = (sys - released - stack).max(0.0);
                acc.insert(("go.memory.used", vec![("go.memory.type", "other".into())]), other);
            }
            if let Some(v) = get(&acc, "go.memory.heap", &[("state", "alloc")]) {
                acc.insert(("krm.runtime.memory.heap", vec![]), v);
            }
        }
        Runtime::Beam => {
            if let Some(v) = get(&acc, "beam.memory.total", &[]) {
                acc.insert(("krm.runtime.memory.heap", vec![]), v);
            }
        }
        Runtime::Ruby => {
            let (major, minor) = (get(&acc, "ruby.gc.major.count", &[]), get(&acc, "ruby.gc.minor.count", &[]));
            if let (None, Some(a), Some(b)) = (get(&acc, "ruby.gc.count", &[]), major, minor) {
                acc.insert(("ruby.gc.count", vec![]), a + b);
            }
        }
        Runtime::Php => {
            let (hits, misses) = (get(&acc, "php.opcache.hits", &[]), get(&acc, "php.opcache.misses", &[]));
            if let (Some(h), Some(m)) = (hits, misses)
                && h + m > 0.0
            {
                acc.insert(("php.opcache.hit_ratio", vec![]), h / (h + m));
            }
        }
        _ => {}
    }
    let mut out = Reading::default();
    for ((metric, labels), v) in acc {
        let labels: Vec<(&str, &str)> = labels.iter().map(|(k, v)| (*k, v.as_str())).collect();
        out.push(metric, &labels, v);
    }
    out.non_empty(&format!(
        "the endpoint answered without any {} runtime metric KRM knows: turn on the exporter's default runtime metrics, \
         or check the endpoint's path",
        runtime.as_str()
    ))
}
