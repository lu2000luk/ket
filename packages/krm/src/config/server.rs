//! The server-held configuration (26 §5.2–§5.3). Ket edits it in the dashboard and pushes it; `[standalone]` in
//! `krm.toml` uses the same shape. Collector fields are optional: an unset field takes the catalog default, so a
//! partial config (a profile, an override) never resets what it does not name.
//!
//! The JSON Schema generated from these types (`krm config schema`) is committed as `packages/krm/config.schema.json`
//! and embedded by the server (#551); a test keeps it equal to the types.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::custom::{self, ChecksConfig, ExecConfig, LogsConfig, OtlpLocalConfig, ScrapeConfig};
use super::dur::Dur;
use super::runtimes::{self, RuntimeTarget};
use crate::filter::{self, Filter};
use crate::semconv::{self, Kind};

pub const MIN_INTERVAL: Dur = Dur::ms(100);
pub const MAX_INTERVAL: Dur = Dur::hours(1);
/// Upper bounds of what a config may ask for.
const MAX_ITEMS: u32 = 10_000;
const MAX_GPU_PROCESSES: u32 = 1_000;
const MAX_PORTS: usize = 1_024;

/// Full configuration of one monitor.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ServerConfig {
    /// Built-in collectors (26 §4.3); every one can be switched off, re-timed and filtered.
    pub collectors: Collectors,
    /// Language runtimes to read (26 §6). Detection lists what runs; only a target here is read.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 256))]
    pub runtimes: Vec<RuntimeTarget>,
    /// How often a batch is sent (1s..10m).
    pub flush_interval: Dur,
    /// A batch also flushes at this many series.
    pub max_batch_series: u32,
    /// A batch also flushes at this many encoded bytes.
    pub max_batch_bytes: u64,
    pub compression: Compression,
    /// Static labels on every series of this monitor (≤ 32 keys, values ≤ 256 bytes).
    pub labels: BTreeMap<String, String>,
    /// Collector labels dropped from every series.
    pub drop_labels: Vec<String>,
    /// Collector labels renamed on every series (`from` → `to`).
    pub rename_labels: BTreeMap<String, String>,
    /// Storage retention (applied by the server, 26 §12.2).
    pub retention: Retention,
    pub buffer: BufferConfig,
    pub transport: TransportConfig,
    /// New series beyond this many are dropped at the agent and counted (`krm.series.dropped`).
    pub max_series: u32,
    pub agent: AgentConfig,
    /// Which keys ignore `krm.toml` `[overrides]`: `"none"`, `"all"`, or a list of key paths.
    pub lock: Lock,
}

impl Default for ServerConfig {
    fn default() -> Self {
        Self {
            collectors: Collectors::default(),
            runtimes: Vec::new(),
            flush_interval: Dur::secs(10),
            max_batch_series: 2000,
            max_batch_bytes: 1 << 20,
            compression: Compression::Zstd,
            labels: BTreeMap::new(),
            drop_labels: Vec::new(),
            rename_labels: BTreeMap::new(),
            retention: Retention::default(),
            buffer: BufferConfig::default(),
            transport: TransportConfig::default(),
            max_series: 20_000,
            agent: AgentConfig::default(),
            lock: Lock::Mode(LockMode::None),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct Collectors {
    pub cpu: CollectorConfig,
    pub memory: CollectorConfig,
    pub disk: CollectorConfig,
    pub network: CollectorConfig,
    pub uptime: CollectorConfig,
    pub temperature: CollectorConfig,
    pub fds: CollectorConfig,
    pub processes: ProcessesConfig,
    pub process_watch: ProcessWatchConfig,
    pub containers: ContainersConfig,
    pub gpu: GpuConfig,
    pub battery: CollectorConfig,
    pub systemd: CollectorConfig,
    pub windows_services: CollectorConfig,
    pub tcp: TcpConfig,
    #[serde(rename = "self")]
    pub self_: CollectorConfig,
    pub exec: ExecConfig,
    pub scrape: ScrapeConfig,
    pub checks: ChecksConfig,
    pub logs: LogsConfig,
    pub otlp_local: OtlpLocalConfig,
    pub runtimes: RuntimesConfig,
}

impl Collectors {
    pub fn get(&self, name: &str) -> Option<&CollectorConfig> {
        Some(match name {
            "cpu" => &self.cpu,
            "memory" => &self.memory,
            "disk" => &self.disk,
            "network" => &self.network,
            "uptime" => &self.uptime,
            "temperature" => &self.temperature,
            "fds" => &self.fds,
            "processes" => &self.processes.base,
            "process_watch" => &self.process_watch.base,
            "containers" => &self.containers.base,
            "gpu" => &self.gpu.base,
            "battery" => &self.battery,
            "systemd" => &self.systemd,
            "windows_services" => &self.windows_services,
            "tcp" => &self.tcp.base,
            "self" => &self.self_,
            "exec" => &self.exec.base,
            "scrape" => &self.scrape.base,
            "checks" => &self.checks.base,
            "logs" => &self.logs.base,
            "otlp_local" => &self.otlp_local.base,
            "runtimes" => &self.runtimes.base,
            _ => return None,
        })
    }
}

/// The `runtimes` collector: detection, and the interval of targets that set none [15s].
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct RuntimesConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// List the language runtimes on the machine [true].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detect: Option<bool>,
    /// How often the list is refreshed (10s..1h) [1m].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detect_interval: Option<Dur>,
}

/// One collector. Unset fields take the catalog defaults.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct CollectorConfig {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    /// Interval for every metric of the collector (100ms..1h); a metric's own interval wins.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// Longest a run may take before it counts as missed [80 % of the interval].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deadline: Option<Dur>,
    /// Most things reported after the filters: mounts, interfaces, sensors, containers, GPUs, units, services, or the
    /// processes of one `each` watch (1..10000) [the catalog's `max_items`; 0 there: the collector has no such limit].
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 10000))]
    pub max_items: Option<u32>,
    /// Include/exclude per dimension (`mounts`, `fs_types`, `devices`, `interfaces`, `cpus`, `sensors`,
    /// `processes`, `containers`, …: the catalog lists each collector's).
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub filters: BTreeMap<String, FilterSpec>,
    /// Per-metric settings by metric name.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub metrics: BTreeMap<String, MetricConfig>,
}

/// The `processes` collector: the `top_n` processes using most CPU and the `top_n` using most memory.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ProcessesConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// How many processes to report by CPU, and how many by memory (1..100) [10].
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 100))]
    pub top_n: Option<u32>,
    /// Command lines on `process.info` [off]. They often hold secrets: `redacted` masks values after `=`,
    /// password-style flags and URL credentials as well as it can; `full` sends them as they are.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cmdline: Option<CmdlineMode>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CmdlineMode {
    #[default]
    Off,
    Redacted,
    Full,
}

/// The `process_watch` collector: processes watched by name (26 §4.4). Off until a watch exists.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ProcessWatchConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Watches (at most 100, unique names).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 100))]
    pub watches: Vec<Watch>,
}

/// One named watch: `krm.watch.up` is 1 while at least one process matches.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Watch {
    /// The `watch` label.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    pub r#match: WatchMatch,
    /// `sum` adds all matching processes into one series, `each` keeps one series per process [sum].
    #[serde(default)]
    pub aggregate: WatchAggregate,
    /// Labels `krm.watch.up` with `alert_if_absent="true"`, which Ket's "Watched process down" alert rule selects.
    #[serde(default)]
    pub alert_if_absent: bool,
}

/// What a process must have; every field that is set must match. Patterns are globs, or regexes written `/…/`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct WatchMatch {
    /// Executable path, or its file name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exe: Option<String>,
    /// Process name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Whole command line, arguments joined by spaces (read on the machine, never sent).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cmdline: Option<String>,
    /// Owner.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    /// Path of a file that holds the process id.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pidfile: Option<String>,
    /// systemd unit (Linux); `.service` may be left out.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub systemd_unit: Option<String>,
    /// Container name (Linux; needs the `containers` collector).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum WatchAggregate {
    #[default]
    Sum,
    Each,
}

/// The `containers` collector.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ContainersConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Docker or Podman API endpoints (`unix:///path`, `npipe://name` or `http://host:port`) [the usual sockets].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 16))]
    pub sockets: Vec<String>,
    /// Container labels to add to every series as `container.label.<key>`: globs, or regexes written `/…/` [none].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 32))]
    pub labels: Vec<String>,
}

/// The `gpu` collector.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct GpuConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Most processes reported per GPU, by GPU memory (1..1000) [50].
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 1000))]
    pub max_processes: Option<u32>,
}

/// The `tcp` collector.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct TcpConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Local ports to count connections for, by state (at most 1024) [none].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 1024), inner(range(min = 1)))]
    pub ports: Vec<u16>,
}

/// Globs, or regexes written `/…/`; `exclude` wins; an empty `include` keeps everything. A set list replaces the
/// default list of that side.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct FilterSpec {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub include: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exclude: Option<Vec<String>>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct MetricConfig {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// `window` aggregates points locally; required for intervals under 1s.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub aggregate: Option<Aggregate>,
    /// Aggregation window (≥ the interval, ≤ the flush interval) [the flush interval].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub window: Option<Dur>,
    /// Stats per window [avg, min, max, p95]; counters always keep `last` and add `rate` when asked.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stats: Option<Vec<Stat>>,
    /// Collector labels dropped from this metric.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub drop_labels: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Aggregate {
    Off,
    Window,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Stat {
    Min,
    Max,
    Avg,
    P95,
    Last,
    Count,
    /// Counters only: per-second increase over the window.
    Rate,
}

pub const DEFAULT_STATS: &[Stat] = &[Stat::Avg, Stat::Min, Stat::Max, Stat::P95];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Compression {
    Zstd,
    Gzip,
    None,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct Retention {
    /// Raw points (≥ 1h, or 0 to keep only rollups).
    pub raw: Dur,
    #[serde(rename = "1m")]
    pub m1: Dur,
    #[serde(rename = "1h")]
    pub h1: Dur,
    #[serde(rename = "1d")]
    pub d1: Dur,
    /// Per-metric overrides by metric name.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub metrics: BTreeMap<String, MetricRetention>,
}

impl Default for Retention {
    fn default() -> Self {
        Self {
            raw: Dur::hours(72),
            m1: Dur::days(30),
            h1: Dur::days(400),
            d1: Dur::days(1825),
            metrics: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct MetricRetention {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub raw: Option<Dur>,
    #[serde(rename = "1m", skip_serializing_if = "Option::is_none")]
    pub m1: Option<Dur>,
    #[serde(rename = "1h", skip_serializing_if = "Option::is_none")]
    pub h1: Option<Dur>,
    #[serde(rename = "1d", skip_serializing_if = "Option::is_none")]
    pub d1: Option<Dur>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct BufferConfig {
    /// Disk buffer cap in bytes.
    pub max_bytes: u64,
    pub policy: BufferPolicy,
    pub segment_bytes: u64,
    /// Resend pace as a multiple of the flush rate.
    pub resend_rate: f64,
    /// Send live batches before buffered ones (false: strict order).
    pub live_first: bool,
}

impl Default for BufferConfig {
    fn default() -> Self {
        Self {
            max_bytes: 512 << 20,
            policy: BufferPolicy::DropOldest,
            segment_bytes: 8 << 20,
            resend_rate: 4.0,
            live_first: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum BufferPolicy {
    DropOldest,
    DropNewest,
    /// Collection pauses while the buffer is full.
    Block,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct TransportConfig {
    pub mode: TransportMode,
    pub otlp: OtlpConfig,
    pub timeout: Dur,
}

impl Default for TransportConfig {
    fn default() -> Self {
        Self { mode: TransportMode::Native, otlp: OtlpConfig::default(), timeout: Dur::secs(10) }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum TransportMode {
    Native,
    Otlp,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct OtlpConfig {
    /// Collector base URL; unset sends to Ket's own receiver.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    pub protocol: OtlpProtocol,
    /// Extra headers (values are vault references resolved by the server).
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    pub temporality: Temporality,
    pub aggregate_as: AggregateAs,
}

impl Default for OtlpConfig {
    fn default() -> Self {
        Self {
            endpoint: None,
            protocol: OtlpProtocol::HttpProtobuf,
            headers: BTreeMap::new(),
            temporality: Temporality::Cumulative,
            aggregate_as: AggregateAs::Summary,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub enum OtlpProtocol {
    #[serde(rename = "http/protobuf")]
    HttpProtobuf,
    #[serde(rename = "http/json")]
    HttpJson,
    #[serde(rename = "grpc")]
    Grpc,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Temporality {
    Cumulative,
    Delta,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum AggregateAs {
    Summary,
    Gauges,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct AgentConfig {
    /// Tokio worker threads (1..8).
    pub worker_threads: u8,
    pub log_level: LogLevel,
    pub clock: ClockConfig,
}

impl Default for AgentConfig {
    fn default() -> Self {
        Self { worker_threads: 2, log_level: LogLevel::Info, clock: ClockConfig { correct: true } }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Error,
    Warn,
    Info,
    Debug,
    Trace,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ClockConfig {
    /// Shift points by the skew the hello measured.
    pub correct: bool,
}

impl Default for ClockConfig {
    fn default() -> Self {
        Self { correct: true }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(untagged)]
pub enum Lock {
    Mode(LockMode),
    Keys(Vec<String>),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum LockMode {
    None,
    All,
}

impl Default for Lock {
    fn default() -> Self {
        Lock::Mode(LockMode::None)
    }
}

impl Lock {
    /// Whether `path` (dotted) is locked: `all`, or a listed key equal to it or a parent of it.
    pub fn locks(&self, path: &str) -> bool {
        match self {
            Lock::Mode(LockMode::None) => false,
            Lock::Mode(LockMode::All) => true,
            Lock::Keys(keys) => keys
                .iter()
                .any(|k| path == k || path.strip_prefix(k.as_str()).is_some_and(|rest| rest.starts_with('.'))),
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Resolution: the config plus the catalog → what the scheduler runs.

#[derive(Debug, Clone)]
pub struct ResolvedMetric {
    pub name: &'static str,
    pub kind: Kind,
    pub unit: &'static str,
    pub enabled: bool,
    pub interval: Dur,
    /// `Some` when points are aggregated locally.
    pub window: Option<(Dur, Vec<Stat>)>,
    pub drop_labels: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct ResolvedCollector {
    pub name: &'static str,
    pub enabled: bool,
    /// Scheduler tick: the shortest interval of its enabled metrics.
    pub tick: Dur,
    pub deadline: Dur,
    pub filters: BTreeMap<&'static str, Filter>,
    pub max_items: usize,
    pub metrics: Vec<ResolvedMetric>,
    /// The whole collector config, for the options only one collector has.
    pub options: Arc<Collectors>,
    /// What the `runtimes` collector reads (empty for the others).
    pub runtimes: RuntimesPlan,
}

#[derive(Debug, Clone)]
pub struct RuntimesPlan {
    pub targets: Vec<RuntimeTarget>,
    /// Interval of a target that sets none.
    pub interval: Dur,
    /// How often runtimes are detected.
    pub detect: Option<Dur>,
}

impl RuntimesPlan {
    fn none() -> Self {
        Self { targets: Vec::new(), interval: Dur::secs(15), detect: None }
    }
}

impl ResolvedCollector {
    pub fn filter(&self, dimension: &str) -> Filter {
        self.filters.get(dimension).cloned().unwrap_or_default()
    }
}

impl ServerConfig {
    fn runtimes_plan(&self) -> RuntimesPlan {
        let c = &self.collectors.runtimes;
        RuntimesPlan {
            targets: self.runtimes.clone(),
            interval: c.base.interval.unwrap_or(Dur::secs(15)),
            detect: c.detect.unwrap_or(true).then(|| c.detect_interval.unwrap_or(Dur::mins(1))),
        }
    }

    /// Every collector of the catalog with its effective settings. Call [`ServerConfig::validate`] first: patterns
    /// that fail to compile resolve to "accept everything".
    pub fn resolve(&self) -> Vec<ResolvedCollector> {
        let options = Arc::new(self.collectors.clone());
        let plan = self.runtimes_plan();
        let own = plan.targets.iter().map(|t| t.interval.unwrap_or(plan.interval));
        // the collector runs as often as its most frequent target and paces the others itself
        let runtimes_tick = own.chain(plan.detect).min();
        semconv::COLLECTORS
            .iter()
            .map(|def| {
                let cc = self.collectors.get(def.name).cloned().unwrap_or_default();
                let configured = custom::configured(&self.collectors, def.name);
                let runtimes = def.name == "runtimes";
                let enabled = configured
                    && cc.enabled.unwrap_or(def.default_enabled)
                    && (!runtimes || runtimes_tick.is_some());
                let metrics: Vec<ResolvedMetric> = semconv::metrics_of(def.name)
                    .map(|m| {
                        let mc = cc.metrics.get(m.name).cloned().unwrap_or_default();
                        let common = if runtimes { runtimes_tick } else { cc.interval };
                        let interval = mc.interval.or(common).unwrap_or(Dur(m.default_interval_ms));
                        let window = match mc.aggregate {
                            Some(Aggregate::Window) => Some((
                                mc.window.unwrap_or(self.flush_interval),
                                mc.stats.clone().unwrap_or_else(|| DEFAULT_STATS.to_vec()),
                            )),
                            _ => None,
                        };
                        ResolvedMetric {
                            name: m.name,
                            kind: m.kind,
                            unit: m.unit,
                            enabled: enabled && mc.enabled.unwrap_or(true),
                            interval,
                            window,
                            drop_labels: mc.drop_labels.clone(),
                        }
                    })
                    .collect();
                let tick = metrics.iter().filter(|m| m.enabled).map(|m| m.interval).min().unwrap_or(MAX_INTERVAL);
                let deadline = cc.deadline.unwrap_or(Dur(tick.as_ms() * 4 / 5));
                let filters = def
                    .filters
                    .iter()
                    .map(|f| {
                        let spec = cc.filters.get(f.dimension).cloned().unwrap_or_default();
                        let inc = spec.include.unwrap_or_else(|| f.include.iter().map(|s| s.to_string()).collect());
                        let exc = spec.exclude.unwrap_or_else(|| f.exclude.iter().map(|s| s.to_string()).collect());
                        (f.dimension, Filter::new(&inc, &exc).unwrap_or_default())
                    })
                    .collect();
                ResolvedCollector {
                    name: def.name,
                    enabled: enabled && metrics.iter().any(|m| m.enabled),
                    tick,
                    deadline,
                    filters,
                    max_items: cc.max_items.map_or(def.max_items, |n| n as usize),
                    metrics,
                    options: options.clone(),
                    runtimes: if runtimes { plan.clone() } else { RuntimesPlan::none() },
                }
            })
            .collect()
    }

    /// Every problem with the config, as `path: message` lines; empty when valid (26 §5.3, §25).
    pub fn validate(&self) -> Vec<String> {
        let mut errs = Vec::new();
        let mut err = |path: String, msg: String| errs.push(format!("{path}: {msg}"));

        if !(Dur::secs(1)..=Dur::mins(10)).contains(&self.flush_interval) {
            err("flush_interval".into(), "must be between 1s and 10m".into());
        }
        if !(1..=50_000).contains(&self.max_batch_series) {
            err("max_batch_series".into(), "must be between 1 and 50000".into());
        }
        if !(1024..=8 << 20).contains(&self.max_batch_bytes) {
            err("max_batch_bytes".into(), "must be between 1 KiB and 8 MiB".into());
        }
        if self.max_series == 0 {
            err("max_series".into(), "must be at least 1".into());
        }
        if self.labels.len() > 32 {
            err("labels".into(), "at most 32 static labels".into());
        }
        for (k, v) in &self.labels {
            if !valid_label_key(k) {
                err(format!("labels.{k}"), "keys are [A-Za-z_][A-Za-z0-9_.]*, at most 64 bytes".into());
            }
            if ["monitor", "host.name"].contains(&k.as_str()) {
                err(format!("labels.{k}"), "is set by KRM".into());
            }
            if v.len() > 256 || v.contains('\0') {
                err(format!("labels.{k}"), "values are at most 256 bytes, no NUL".into());
            }
        }
        for (from, to) in &self.rename_labels {
            if !valid_label_key(to) || ["monitor", "host.name"].contains(&to.as_str()) {
                err(format!("rename_labels.{from}"), format!("cannot rename to {to:?}"));
            }
        }
        let r = &self.retention;
        retention_checks(&mut err, "retention", Some(r.raw), Some(r.m1), Some(r.h1), Some(r.d1));
        for (name, mr) in &r.metrics {
            if semconv::metric(name).is_none() {
                err(format!("retention.metrics.{name}"), "unknown metric".into());
            }
            retention_checks(&mut err, &format!("retention.metrics.{name}"), mr.raw, mr.m1, mr.h1, mr.d1);
        }
        let b = &self.buffer;
        if b.segment_bytes == 0 || b.segment_bytes > b.max_bytes {
            err("buffer.segment_bytes".into(), "must be between 1 byte and buffer.max_bytes".into());
        }
        if !(b.resend_rate > 0.0 && b.resend_rate.is_finite()) {
            err("buffer.resend_rate".into(), "must be a positive number".into());
        }
        if self.transport.timeout < Dur::secs(1) {
            err("transport.timeout".into(), "must be at least 1s".into());
        }
        if let Some(ep) = &self.transport.otlp.endpoint
            && !(ep.starts_with("https://") || ep.starts_with("http://"))
        {
            err("transport.otlp.endpoint".into(), "must be an http(s) URL".into());
        }
        if !(1..=8).contains(&self.agent.worker_threads) {
            err("agent.worker_threads".into(), "must be between 1 and 8".into());
        }
        if let Lock::Keys(keys) = &self.lock {
            for k in keys.iter().filter(|k| k.is_empty()) {
                err("lock".into(), format!("empty key path {k:?}"));
            }
        }
        self.validate_collectors(&mut err);
        runtimes::validate(&self.runtimes, &mut err);
        let r = &self.collectors.runtimes;
        if r.detect_interval.is_some_and(|v| !(Dur::secs(10)..=Dur::hours(1)).contains(&v)) {
            err("collectors.runtimes.detect_interval".into(), "must be between 10s and 1h".into());
        }
        if r.base.interval.is_some_and(|v| v < Dur::secs(1)) {
            err("collectors.runtimes.interval".into(), "must be at least 1s".into());
        }
        errs
    }

    fn validate_collectors(&self, err: &mut impl FnMut(String, String)) {
        for def in semconv::COLLECTORS {
            let Some(cc) = self.collectors.get(def.name) else { continue };
            let base = format!("collectors.{}", def.name);
            if let Some(iv) = cc.interval
                && !(MIN_INTERVAL..=MAX_INTERVAL).contains(&iv)
            {
                err(format!("{base}.interval"), "must be between 100ms and 1h".into());
            }
            match cc.max_items {
                Some(_) if def.max_items == 0 => {
                    let instead = if def.name == "processes" { ": use top_n" } else { "" };
                    err(format!("{base}.max_items"), format!("the {} collector has no such limit{instead}", def.name));
                }
                Some(n) if !(1..=MAX_ITEMS).contains(&n) => {
                    err(format!("{base}.max_items"), format!("must be between 1 and {MAX_ITEMS}"));
                }
                _ => {}
            }
            for (dim, spec) in &cc.filters {
                if !def.filters.iter().any(|f| f.dimension == dim) {
                    let known: Vec<&str> = def.filters.iter().map(|f| f.dimension).collect();
                    err(format!("{base}.filters.{dim}"), format!("unknown filter (known: {})", known.join(", ")));
                }
                for p in spec.include.iter().chain(spec.exclude.iter()).flatten() {
                    if let Err(e) = filter::check_pattern(p) {
                        err(format!("{base}.filters.{dim}"), e);
                    }
                }
            }
            for (name, mc) in &cc.metrics {
                let path = format!("{base}.metrics.{name}");
                match semconv::metric(name) {
                    Some(m) if m.collector == def.name => {
                        if mc.stats.iter().flatten().any(|s| *s == Stat::Rate) && m.kind != Kind::Counter {
                            err(path.clone(), "rate is for counters only".into());
                        }
                    }
                    _ => err(path.clone(), format!("not a metric of the {} collector", def.name)),
                }
                if let Some(iv) = mc.interval
                    && !(MIN_INTERVAL..=MAX_INTERVAL).contains(&iv)
                {
                    err(format!("{path}.interval"), "must be between 100ms and 1h".into());
                }
                if mc.stats.as_ref().is_some_and(|s| s.is_empty()) {
                    err(format!("{path}.stats"), "name at least one stat".into());
                }
            }
        }
        self.validate_options(err);
        custom::validate(&self.collectors, err);
        if let Err(e) = custom::missing_secret(&self.transport) {
            err("transport.otlp.headers".into(), e);
        }
        // interval rules on the resolved values, so collector-level intervals are checked per metric too
        for rc in self.resolve() {
            if let Some(dl) = self.collectors.get(rc.name).and_then(|c| c.deadline)
                && (dl > rc.tick || dl.as_ms() == 0)
            {
                err(format!("collectors.{}.deadline", rc.name), "must be above 0 and at most the interval".into());
            }
            for m in rc.metrics.iter().filter(|m| m.enabled) {
                let path = format!("collectors.{}.metrics.{}", rc.name, m.name);
                match &m.window {
                    None if m.interval < Dur::secs(1) => err(
                        path,
                        "a sub-second interval needs aggregate = \"window\" with a window of at least 1s".into(),
                    ),
                    Some((w, _)) if *w < Dur::secs(1) && m.interval < Dur::secs(1) => {
                        err(format!("{path}.window"), "must be at least 1s for a sub-second interval".into())
                    }
                    Some((w, _)) if *w < m.interval || *w > self.flush_interval => {
                        err(format!("{path}.window"), "must be ≥ the interval and ≤ the flush interval".into())
                    }
                    _ => {}
                }
            }
        }
    }
}

impl ServerConfig {
    fn validate_options(&self, err: &mut impl FnMut(String, String)) {
        let c = &self.collectors;
        if c.processes.top_n.is_some_and(|n| !(1..=100).contains(&n)) {
            err("collectors.processes.top_n".into(), "must be between 1 and 100".into());
        }
        if c.gpu.max_processes.is_some_and(|n| !(1..=MAX_GPU_PROCESSES).contains(&n)) {
            err("collectors.gpu.max_processes".into(), format!("must be between 1 and {MAX_GPU_PROCESSES}"));
        }
        if c.process_watch.watches.len() > 100 {
            err("collectors.process_watch.watches".into(), "at most 100 watches".into());
        }
        let mut names = BTreeSet::new();
        for (i, w) in c.process_watch.watches.iter().enumerate() {
            let path = format!("collectors.process_watch.watches.{i}");
            if w.name.is_empty() || w.name.len() > 64 || w.name.contains('\0') {
                err(format!("{path}.name"), "must be 1 to 64 bytes".into());
            } else if !names.insert(&w.name) {
                err(format!("{path}.name"), format!("another watch is named {:?}", w.name));
            }
            let m = &w.r#match;
            let patterns = [
                ("exe", &m.exe),
                ("name", &m.name),
                ("cmdline", &m.cmdline),
                ("user", &m.user),
                ("systemd_unit", &m.systemd_unit),
                ("container", &m.container),
            ];
            if m.pidfile.is_none() && patterns.iter().all(|(_, p)| p.is_none()) {
                err(
                    format!("{path}.match"),
                    "set at least one of exe, name, cmdline, user, pidfile, systemd_unit or container".into(),
                );
            }
            for (key, p) in patterns {
                match p.as_deref() {
                    Some("") => err(format!("{path}.match.{key}"), "empty pattern".into()),
                    Some(p) => {
                        if let Err(e) = filter::check_pattern(p) {
                            err(format!("{path}.match.{key}"), e);
                        }
                    }
                    None => {}
                }
            }
            if m.pidfile.as_deref().is_some_and(|p| p.is_empty() || p.contains('\0')) {
                err(format!("{path}.match.pidfile"), "must be a file path".into());
            }
            if m.container.is_some() && c.containers.base.enabled == Some(false) {
                err(format!("{path}.match.container"), "needs the containers collector, which is off".into());
            }
        }
        for (i, sock) in c.containers.sockets.iter().enumerate() {
            if let Err(e) = crate::collect::docker::Endpoint::parse(sock) {
                err(format!("collectors.containers.sockets.{i}"), e);
            }
        }
        for (i, p) in c.containers.labels.iter().enumerate() {
            if let Err(e) = filter::check_pattern(p) {
                err(format!("collectors.containers.labels.{i}"), e);
            }
        }
        if c.tcp.ports.len() > MAX_PORTS {
            err("collectors.tcp.ports".into(), format!("at most {MAX_PORTS} ports"));
        }
        if c.tcp.ports.contains(&0) {
            err("collectors.tcp.ports".into(), "ports are 1 to 65535".into());
        }
    }
}

fn retention_checks(
    err: &mut impl FnMut(String, String),
    base: &str,
    raw: Option<Dur>,
    m1: Option<Dur>,
    h1: Option<Dur>,
    d1: Option<Dur>,
) {
    if raw.is_some_and(|d| d.as_ms() != 0 && d < Dur::hours(1)) {
        err(format!("{base}.raw"), "must be 0 or at least 1h".into());
    }
    for (key, v, min, label) in
        [("1m", m1, Dur::days(1), "1d"), ("1h", h1, Dur::days(7), "7d"), ("1d", d1, Dur::days(30), "30d")]
    {
        if v.is_some_and(|d| d < min) {
            err(format!("{base}.{key}"), format!("must be at least {label}"));
        }
    }
}

pub fn valid_label_key(k: &str) -> bool {
    let mut chars = k.chars();
    k.len() <= 64
        && chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.')
}

/// The JSON Schema of [`ServerConfig`] (`krm config schema`).
pub fn schema() -> serde_json::Value {
    let mut s = serde_json::to_value(schemars::schema_for!(ServerConfig)).expect("schema serializes");
    s["$id"] = "https://ket.dev/schemas/krm/config.schema.json".into();
    s["title"] = "KRM monitor configuration".into();
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(json: serde_json::Value) -> ServerConfig {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn defaults_are_valid_and_follow_the_catalog() {
        let c = ServerConfig::default();
        assert!(c.validate().is_empty(), "{:?}", c.validate());
        let r = c.resolve();
        let disk = r.iter().find(|c| c.name == "disk").unwrap();
        let iv = |n: &str| disk.metrics.iter().find(|m| m.name == n).unwrap().interval;
        assert_eq!(iv("system.filesystem.usage"), Dur::secs(30));
        assert_eq!(iv("system.disk.io"), Dur::secs(10));
        assert_eq!(disk.tick, Dur::secs(10));
        assert_eq!(disk.deadline, Dur::secs(8));
        assert!(!disk.filter("fs_types").allows("tmpfs"));
        assert!(disk.filter("fs_types").allows("ext4"));
    }

    #[test]
    fn metric_interval_wins_over_collector_interval() {
        let c = cfg(serde_json::json!({"collectors": {"disk": {"interval": "1m",
            "metrics": {"system.disk.io": {"interval": "5s"}}}}}));
        let r = c.resolve();
        let disk = r.iter().find(|c| c.name == "disk").unwrap();
        let iv = |n: &str| disk.metrics.iter().find(|m| m.name == n).unwrap().interval;
        assert_eq!(iv("system.disk.io"), Dur::secs(5));
        assert_eq!(iv("system.filesystem.usage"), Dur::mins(1));
        assert_eq!(disk.tick, Dur::secs(5));
    }

    #[test]
    fn sub_second_needs_a_window_of_at_least_one_second() {
        let bad = cfg(serde_json::json!({"collectors": {"cpu": {"metrics":
            {"system.cpu.utilization": {"interval": "100ms"}}}}}));
        assert!(bad.validate().iter().any(|e| e.contains("sub-second")), "{:?}", bad.validate());
        let short = cfg(serde_json::json!({"collectors": {"cpu": {"metrics":
            {"system.cpu.utilization": {"interval": "100ms", "aggregate": "window", "window": "500ms"}}}}}));
        assert!(short.validate().iter().any(|e| e.contains("at least 1s")), "{:?}", short.validate());
        let ok = cfg(serde_json::json!({"collectors": {"cpu": {"metrics":
            {"system.cpu.utilization": {"interval": "100ms", "aggregate": "window", "window": "1s"}}}}}));
        assert!(ok.validate().is_empty(), "{:?}", ok.validate());
        let too_long = cfg(serde_json::json!({"collectors": {"cpu": {"metrics":
            {"system.cpu.utilization": {"aggregate": "window", "window": "1m"}}}}}));
        assert!(too_long.validate().iter().any(|e| e.contains("flush interval")));
    }

    #[test]
    fn validation_catches_bad_values() {
        let c = cfg(serde_json::json!({
            "flush_interval": "500ms",
            "labels": {"monitor": "x", "9bad": "y"},
            "retention": {"raw": "10m", "1h": "1d"},
            "agent": {"worker_threads": 9},
            "collectors": {
                "network": {"interval": "2h", "filters": {"interfaces": {"include": ["/a(/"]}, "bogus": {}}},
                "cpu": {"metrics": {"system.memory.usage": {}, "system.cpu.utilization": {"stats": ["rate"]}}}
            }
        }));
        let errs = c.validate().join("\n");
        for needle in [
            "flush_interval",
            "labels.monitor",
            "labels.9bad",
            "retention.raw",
            "retention.1h",
            "agent.worker_threads",
            "collectors.network.interval",
            "bad regex",
            "filters.bogus",
            "not a metric of the cpu collector",
            "rate is for counters only",
        ] {
            assert!(errs.contains(needle), "missing {needle} in\n{errs}");
        }
    }

    #[test]
    fn collector_options() {
        assert!(!ServerConfig::default().resolve().iter().any(|c| c.name == "process_watch" && c.enabled));
        let c = cfg(serde_json::json!({"collectors": {
            "processes": {"top_n": 0, "interval": "30s", "cmdline": "redacted"},
            "process_watch": {"watches": [
                {"name": "db", "match": {"exe": "/usr/lib/postgresql/*/bin/postgres"}, "aggregate": "each"},
                {"name": "db", "match": {"name": "/a(/"}},
                {"name": "none", "match": {}},
                {"name": "web", "match": {"container": "web"}}
            ]},
            "containers": {"enabled": false, "sockets": ["unix:///run/podman/podman.sock", "tcp://x"]},
            "tcp": {"ports": [443, 0], "max_items": 5},
            "systemd": {"max_items": 700}, "gpu": {"max_items": 0, "max_processes": 2000}
        }}));
        let errs = c.validate().join("\n");
        for needle in [
            "processes.top_n",
            "watches.1.name: another watch",
            "watches.1.match.name: bad regex",
            "watches.2.match: set at least one",
            "watches.3.match.container: needs the containers collector",
            "containers.sockets.1",
            "tcp.ports",
            "tcp.max_items: the tcp collector has no such limit",
            "gpu.max_items: must be between",
            "gpu.max_processes",
        ] {
            assert!(errs.contains(needle), "missing {needle} in\n{errs}");
        }
        assert!(!errs.contains("sockets.0") && !errs.contains("watches.0"), "{errs}");
        let r = c.resolve();
        assert!(r.iter().any(|c| c.name == "process_watch" && c.enabled));
        assert_eq!(r.iter().find(|c| c.name == "processes").unwrap().tick, Dur::secs(30));
        let max = |n: &str| r.iter().find(|c| c.name == n).unwrap().max_items;
        assert_eq!((max("systemd"), max("containers")), (700, 500));
    }

    #[test]
    fn locks() {
        assert!(!Lock::default().locks("flush_interval"));
        assert!(Lock::Mode(LockMode::All).locks("flush_interval"));
        let l = Lock::Keys(vec!["collectors.disk".into()]);
        assert!(l.locks("collectors.disk"));
        assert!(l.locks("collectors.disk.interval"));
        assert!(!l.locks("collectors.diskx"));
        assert!(!l.locks("collectors"));
        let parsed: Lock = serde_json::from_str("\"all\"").unwrap();
        assert_eq!(parsed, Lock::Mode(LockMode::All));
        let parsed: Lock = serde_json::from_str("[\"labels\"]").unwrap();
        assert_eq!(parsed, Lock::Keys(vec!["labels".into()]));
    }

    #[test]
    fn disabled_collector_disables_its_metrics() {
        let c = cfg(serde_json::json!({"collectors": {"temperature": {"enabled": false}}}));
        let r = c.resolve();
        let t = r.iter().find(|c| c.name == "temperature").unwrap();
        assert!(!t.enabled);
        assert!(t.metrics.iter().all(|m| !m.enabled));
    }
}
