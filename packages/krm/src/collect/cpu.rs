//! `cpu`: utilization total and per core, load, context switches, interrupts, PSI and the cgroup quota.

use std::sync::Arc;

use super::host::{CpuTimes, Host, Psi};
use super::{CollectError, Collector, Due, Sample};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

pub struct CpuCollector {
    host: Arc<dyn Host>,
    cpus: Filter,
    prev: Option<(CpuTimes, Vec<CpuTimes>)>,
}

impl CpuCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self { host, cpus: rc.filter("cpus"), prev: None }
    }
}

const UTIL: &str = "system.cpu.utilization";
const CORE: &str = "krm.cpu.core.utilization";

/// PSI samples (`kind` some/full × `window` avg10/avg60/avg300) as ratios.
pub(crate) fn psi_samples(metric: &'static str, p: &Psi, out: &mut Vec<Sample>) {
    let mut push = |kind: &str, v: &[f64; 3]| {
        for (w, x) in ["avg10", "avg60", "avg300"].iter().zip(v) {
            out.push(Sample::new(metric, x / 100.0).label("kind", kind).label("window", *w));
        }
    };
    push("some", &p.some);
    if let Some(full) = &p.full {
        push("full", full);
    }
}

impl Collector for CpuCollector {
    fn name(&self) -> &'static str {
        "cpu"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let s = self.host.cpu()?;
        if let Some(t) = s.times {
            if let Some((prev, prev_cores)) = &self.prev {
                if due.has(UTIL) {
                    for (state, v) in t.shares_since(prev).unwrap_or_default() {
                        out.push(Sample::new(UTIL, v).label("state", state));
                    }
                }
                if due.has(CORE) && prev_cores.len() == s.core_times.len() {
                    for (i, (now, before)) in s.core_times.iter().zip(prev_cores).enumerate() {
                        let cpu = i.to_string();
                        if !self.cpus.allows(&cpu) {
                            continue;
                        }
                        for (state, v) in now.shares_since(before).unwrap_or_default() {
                            out.push(Sample::new(CORE, v).label("cpu", cpu.clone()).label("state", state));
                        }
                    }
                }
            }
            self.prev = Some((t, s.core_times.clone()));
        }
        // usage-only platforms: busy/idle, and per core when no per-core times exist
        if s.times.is_none()
            && due.has(UTIL)
            && let Some(u) = s.usage
        {
            out.push(Sample::new(UTIL, u).label("state", "busy"));
            out.push(Sample::new(UTIL, 1.0 - u).label("state", "idle"));
        }
        if s.core_times.is_empty() && due.has(CORE) {
            for (i, u) in s.core_usage.iter().enumerate() {
                let cpu = i.to_string();
                if self.cpus.allows(&cpu) {
                    out.push(Sample::new(CORE, *u).label("cpu", cpu.clone()).label("state", "busy"));
                    out.push(Sample::new(CORE, 1.0 - u).label("cpu", cpu).label("state", "idle"));
                }
            }
        }
        let gauge = |out: &mut Vec<Sample>, m: &'static str, v: Option<f64>| {
            if let (true, Some(v)) = (due.has(m), v) {
                out.push(Sample::new(m, v));
            }
        };
        gauge(out, "system.cpu.logical.count", s.logical_count.map(|v| v as f64));
        gauge(out, "system.cpu.load_average.1m", s.load.map(|l| l[0]));
        gauge(out, "system.cpu.load_average.5m", s.load.map(|l| l[1]));
        gauge(out, "system.cpu.load_average.15m", s.load.map(|l| l[2]));
        gauge(out, "system.cpu.context_switches", s.context_switches.map(|v| v as f64));
        gauge(out, "system.cpu.interrupts", s.interrupts.map(|v| v as f64));
        gauge(out, "krm.cgroup.cpu.limit", s.cgroup_limit);
        if let (true, Some(p)) = (due.has("system.cpu.pressure"), &s.pressure) {
            psi_samples("system.cpu.pressure", p, out);
        }
        Ok(())
    }
}
