//! Collectors (26 §4.3). Each one reads a source and pushes [`Sample`]s; the scheduler adds labels, applies the caps
//! and aggregation, and times it.

pub mod containerd;
pub mod containers;
pub mod cpu;
pub mod disk;
pub mod docker;
pub mod fds;
pub mod freebsd;
pub mod gpu;
pub mod host;
pub mod ioreg;
pub mod linux;
pub mod memory;
pub mod network;
#[cfg(any(windows, all(target_os = "linux", target_env = "gnu")))]
pub mod nvml;
pub mod power;
pub mod processes;
pub mod procfs;
pub mod redact;
pub mod selfmon;
pub mod services;
pub mod sys;
pub mod tcp;
pub mod temperature;
pub mod uptime;
pub mod watch;

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::Path;
use std::sync::Arc;

use serde::Serialize;

use crate::config::server::ResolvedCollector;
pub use host::Host;
use selfmon::Stats;

/// Why a collector produced nothing (reported in the status, 26 §9.4).
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "state", content = "reason", rename_all = "snake_case")]
pub enum CollectError {
    /// The source does not exist here (no sensors, not this OS).
    Unavailable(String),
    /// The source exists but KRM may not read it; the text names the grant to add.
    PermissionDenied(String),
    Failed(String),
}

impl CollectError {
    pub fn reason(&self) -> &str {
        let (Self::Unavailable(r) | Self::PermissionDenied(r) | Self::Failed(r)) = self;
        r
    }

    fn reason_mut(&mut self) -> &mut String {
        let (Self::Unavailable(r) | Self::PermissionDenied(r) | Self::Failed(r)) = self;
        r
    }
}

impl fmt::Display for CollectError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CollectError::Unavailable(r) => write!(f, "unavailable: {r}"),
            CollectError::PermissionDenied(r) => write!(f, "permission denied: {r}"),
            CollectError::Failed(r) => write!(f, "error: {r}"),
        }
    }
}

impl From<std::io::Error> for CollectError {
    fn from(e: std::io::Error) -> Self {
        match e.kind() {
            std::io::ErrorKind::NotFound => CollectError::Unavailable(e.to_string()),
            std::io::ErrorKind::PermissionDenied => CollectError::PermissionDenied(e.to_string()),
            _ => CollectError::Failed(e.to_string()),
        }
    }
}

/// One measured value before the pipeline adds the common labels.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Sample {
    pub metric: &'static str,
    pub labels: Vec<(String, String)>,
    pub value: f64,
}

impl Sample {
    pub fn new(metric: &'static str, value: f64) -> Self {
        Self { metric, labels: Vec::new(), value }
    }

    pub fn label(mut self, k: &str, v: impl Into<String>) -> Self {
        self.labels.push((k.to_string(), v.into()));
        self
    }
}

/// Which metrics are due this run; collectors skip reads no due metric needs.
#[derive(Debug, Clone, Default)]
pub struct Due(HashSet<&'static str>, bool);

impl Due {
    pub fn all_of(c: &ResolvedCollector) -> Self {
        Due(c.metrics.iter().filter(|m| m.enabled).map(|m| m.name).collect(), false)
    }
    /// The same metrics for a single run (`krm test`): sources with an interval of their own are read too.
    pub fn now(self) -> Self {
        Due(self.0, true)
    }
    pub fn is_now(&self) -> bool {
        self.1
    }
    pub fn from_names(names: impl IntoIterator<Item = &'static str>) -> Self {
        Due(names.into_iter().collect(), false)
    }
    pub fn has(&self, metric: &str) -> bool {
        self.0.contains(metric)
    }
    pub fn any(&self, metrics: &[&str]) -> bool {
        metrics.iter().any(|m| self.has(m))
    }
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }
}

pub trait Collector: Send {
    fn name(&self) -> &'static str;
    /// Reads the source once. Stateful collectors (rates, deltas) emit those metrics from their second run on.
    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError>;
}

/// Builds the collector named by `rc` (every catalog collector has one).
pub fn build(rc: &ResolvedCollector, host: Arc<dyn Host>, stats: Arc<Stats>) -> Box<dyn Collector> {
    match rc.name {
        "cpu" => Box::new(cpu::CpuCollector::new(host, rc)),
        "memory" => Box::new(memory::MemoryCollector::new(host)),
        "disk" => Box::new(disk::DiskCollector::new(host, rc)),
        "network" => Box::new(network::NetworkCollector::new(host, rc)),
        "uptime" => Box::new(uptime::UptimeCollector::new(host)),
        "temperature" => Box::new(temperature::TemperatureCollector::new(host, rc)),
        "fds" => Box::new(fds::FdsCollector::new(host)),
        "processes" => Box::new(processes::ProcessesCollector::new(host, rc)),
        "process_watch" => Box::new(watch::WatchCollector::new(host, rc, stats)),
        "containers" => Box::new(containers::ContainersCollector::new(host, rc, stats)),
        "gpu" => Box::new(gpu::GpuCollector::new(host, rc)),
        "battery" => Box::new(power::BatteryCollector::new(host)),
        "systemd" => Box::new(services::SystemdCollector::new(host, rc)),
        "windows_services" => Box::new(services::WindowsServicesCollector::new(host, rc)),
        "tcp" => Box::new(tcp::TcpCollector::new(host, rc)),
        "self" => Box::new(selfmon::SelfCollector::new(stats)),
        "logs" => Box::new(selfmon::LogsCollector(stats)),
        "otlp_local" => Box::new(selfmon::OtlpLocalCollector(stats)),
        "runtimes" => {
            let root = host.root().unwrap_or(Path::new("/"));
            Box::new(crate::runtime::RuntimesCollector::new(rc, root, stats))
        }
        other => unreachable!("collector {other} is in the catalog without an implementation"),
    }
}

/// Keeps the first `max` items (0 = no cap); the note says how many `what` were cut and `how` to see them.
pub(crate) fn cap<T>(items: &mut Vec<T>, max: usize, what: &str, how: &str) -> Option<CollectError> {
    if max == 0 || items.len() <= max {
        return None;
    }
    let cut = items.len() - max;
    items.truncate(max);
    Some(CollectError::Unavailable(format!("{cut} {what} over the limit of {max} are not reported: {how}")))
}

/// Adds `e` to what a run already reports: the kind of the first problem, the text of each one once.
pub(crate) fn note(to: &mut Option<CollectError>, e: impl Into<Option<CollectError>>) {
    const MAX_CHARS: usize = 1000;
    let Some(e) = e.into() else { return };
    match to {
        None => *to = Some(e),
        Some(first) => {
            let (all, more) = (first.reason_mut(), e.reason());
            if !all.contains(more) && all.len() + more.len() < MAX_CHARS {
                all.push_str("; ");
                all.push_str(more);
            }
        }
    }
}

/// State series (`…state{state}` = 1): when a thing changes state, the state it left is sent once as 0, so the old
/// series does not read 1 until it ages out.
#[derive(Debug, Default)]
pub(crate) struct States {
    /// key → state, and whether it was seen since the last [`States::forget_unseen`]
    seen: HashMap<String, (Vec<String>, bool)>,
}

impl States {
    /// Pushes `sample` (value 1) with `values` for the labels `names`, and a 0 for the values it replaces.
    pub fn emit_all(&mut self, sample: Sample, key: &str, names: &[&str], values: &[&str], out: &mut Vec<Sample>) {
        let with = |v: f64, values: &[String]| {
            let s = Sample { value: v, ..sample.clone() };
            names.iter().zip(values).fold(s, |s, (n, v)| s.label(n, v.clone()))
        };
        let now: Vec<String> = values.iter().map(|v| v.to_string()).collect();
        out.push(with(1.0, &now));
        if let Some((old, _)) = self.seen.insert(key.to_string(), (now.clone(), true))
            && old != now
        {
            out.push(with(0.0, &old));
        }
    }

    pub fn emit(&mut self, sample: Sample, key: &str, state: &str, out: &mut Vec<Sample>) {
        self.emit_all(sample, key, &["state"], &[state], out);
    }

    /// Drops the things not emitted since the last call.
    pub fn forget_unseen(&mut self) {
        self.seen.retain(|_, (_, seen)| std::mem::take(seen));
    }
}
