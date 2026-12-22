//! Collectors (26 §4.3). Each one reads a source and pushes [`Sample`]s; the scheduler adds labels, applies the caps
//! and aggregation, and times it.

pub mod cpu;
pub mod disk;
pub mod fds;
pub mod freebsd;
pub mod host;
pub mod linux;
pub mod memory;
pub mod network;
pub mod selfmon;
pub mod sys;
pub mod temperature;
pub mod uptime;

use std::collections::HashSet;
use std::fmt;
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
        "self" => Box::new(selfmon::SelfCollector::new(stats)),
        "runtimes" => Box::new(crate::runtime::RuntimesCollector::new(rc, &host.root(), stats)),
        other => unreachable!("collector {other} is in the catalog without an implementation"),
    }
}

/// Keeps the first `max` items (0 = no cap) and says how many were cut.
pub(crate) fn cap<T>(items: &mut Vec<T>, max: usize) -> usize {
    if max == 0 || items.len() <= max {
        return 0;
    }
    let cut = items.len() - max;
    items.truncate(max);
    cut
}
