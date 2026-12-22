//! `self`: KRM's own CPU and RSS, collector durations and misses, series counts, and the transport and buffer
//! counters (`krm.*`).

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use serde::Serialize;
use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System};

use super::{CollectError, Collector, Due, Sample};

/// State of one collector (26 §9.4).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct CollectorStatus {
    /// `ok`, `slow`, `unavailable`, `permission_denied` or `error`.
    pub state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    pub last_duration_s: f64,
    pub deadline_misses: u64,
    /// Current interval after backoff, in ms.
    pub interval_ms: u64,
}

/// Counters shared by the scheduler, the pipeline and the `self` collector.
#[derive(Debug, Default)]
pub struct Stats {
    pub series_active: AtomicU64,
    pub series_dropped: AtomicU64,
    pub points: AtomicU64,
    pub batches_sent: AtomicU64,
    pub duplicates: AtomicU64,
    pub resent_batches: AtomicU64,
    pub send_errors: AtomicU64,
    pub buffer_bytes: AtomicU64,
    pub buffer_batches: AtomicU64,
    pub dropped_batches: AtomicU64,
    pub dropped_points: AtomicU64,
    pub collectors: Mutex<BTreeMap<&'static str, CollectorStatus>>,
    /// Language runtimes found on the machine, for the status inventory (26 §6.1).
    pub runtimes: Mutex<Vec<serde_json::Value>>,
    /// How many were found; `runtimes` holds at most what a report may carry.
    pub runtimes_total: AtomicU64,
}

impl Stats {
    pub fn set_status(&self, name: &'static str, st: CollectorStatus) {
        self.collectors.lock().unwrap_or_else(|p| p.into_inner()).insert(name, st);
    }

    pub fn set_runtimes(&self, found: Vec<serde_json::Value>) {
        self.runtimes_total.store(found.len() as u64, Ordering::Relaxed);
        let found = crate::runtime::detect::limit(found, crate::runtime::detect::MAX_LIST);
        *self.runtimes.lock().unwrap_or_else(|p| p.into_inner()) = found;
    }

    pub fn statuses(&self) -> BTreeMap<&'static str, CollectorStatus> {
        self.collectors.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }
}

pub struct SelfCollector {
    stats: Arc<Stats>,
    sys: Option<(System, Pid)>,
    primed: bool,
}

impl SelfCollector {
    pub fn new(stats: Arc<Stats>) -> Self {
        let sys = System::new().ok().zip(sysinfo::get_current_pid().ok());
        Self { stats, sys, primed: false }
    }
}

impl Collector for SelfCollector {
    fn name(&self) -> &'static str {
        "self"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        if let Some((sys, pid)) = &mut self.sys {
            sys.refresh_processes_specifics(
                ProcessesToUpdate::Some(&[*pid]),
                true,
                ProcessRefreshKind::nothing().with_cpu().with_memory(),
            );
            if let Some(p) = sys.process(*pid) {
                // CPU needs two refreshes; the first one reads 0
                if self.primed && due.has("krm.self.cpu.utilization") {
                    out.push(Sample::new("krm.self.cpu.utilization", f64::from(p.cpu_usage()) / 100.0));
                }
                if due.has("krm.self.memory.rss") {
                    out.push(Sample::new("krm.self.memory.rss", p.memory() as f64));
                }
            }
            self.primed = true;
        }
        for (name, st) in self.stats.statuses() {
            if due.has("krm.collector.duration") {
                out.push(Sample::new("krm.collector.duration", st.last_duration_s).label("collector", name));
            }
            if due.has("krm.collector.deadline_misses") {
                out.push(
                    Sample::new("krm.collector.deadline_misses", st.deadline_misses as f64).label("collector", name),
                );
            }
        }
        let load = |a: &AtomicU64| a.load(Ordering::Relaxed) as f64;
        for (m, v) in [
            ("krm.series.active", load(&self.stats.series_active)),
            ("krm.series.dropped", load(&self.stats.series_dropped)),
            ("krm.points.collected", load(&self.stats.points)),
            ("krm.batches.sent", load(&self.stats.batches_sent)),
            ("krm.batches.resent", load(&self.stats.resent_batches)),
            ("krm.send.errors", load(&self.stats.send_errors)),
            ("krm.buffer.bytes", load(&self.stats.buffer_bytes)),
            ("krm.buffer.batches", load(&self.stats.buffer_batches)),
            ("krm.buffer.dropped_batches", load(&self.stats.dropped_batches)),
            ("krm.buffer.dropped_points", load(&self.stats.dropped_points)),
        ] {
            if due.has(m) {
                out.push(Sample::new(m, v));
            }
        }
        Ok(())
    }
}
