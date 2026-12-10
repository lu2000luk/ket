//! `memory`: RAM and swap usage, page faults, PSI and the cgroup limit.

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample};

pub struct MemoryCollector {
    host: Arc<dyn Host>,
}

impl MemoryCollector {
    pub fn new(host: Arc<dyn Host>) -> Self {
        Self { host }
    }
}

impl Collector for MemoryCollector {
    fn name(&self) -> &'static str {
        "memory"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let m = self.host.memory()?;
        let mut push = |metric: &'static str, v: Option<f64>, label: Option<(&str, &str)>| {
            if let (true, Some(v)) = (due.has(metric), v) {
                let s = Sample::new(metric, v);
                out.push(match label {
                    Some((k, val)) => s.label(k, val),
                    None => s,
                });
            }
        };
        let f = |v: u64| Some(v as f64);
        let state = |s| Some(("state", s));
        push("system.memory.usage", f(m.used()), state("used"));
        push("system.memory.usage", f(m.free), state("free"));
        push("system.memory.usage", m.cached.map(|v| v as f64), state("cached"));
        push("system.memory.usage", m.buffers.map(|v| v as f64), state("buffers"));
        push("system.memory.available", m.available.map(|v| v as f64), None);
        push("system.memory.limit", f(m.total), None);
        let used_share = m.available.map_or(m.used(), |a| m.total.saturating_sub(a));
        push("system.memory.utilization", (m.total > 0).then(|| used_share as f64 / m.total as f64), None);
        if let (Some(total), Some(free)) = (m.swap_total, m.swap_free) {
            push("system.paging.usage", f(total.saturating_sub(free)), state("used"));
            push("system.paging.usage", f(free), state("free"));
            push(
                "system.paging.utilization",
                (total > 0).then(|| (total - free.min(total)) as f64 / total as f64),
                None,
            );
        }
        push("system.paging.faults", m.faults_minor.map(|v| v as f64), Some(("type", "minor")));
        push("system.paging.faults", m.faults_major.map(|v| v as f64), Some(("type", "major")));
        push("krm.cgroup.memory.limit", m.cgroup_limit.map(|v| v as f64), None);
        push("krm.cgroup.memory.usage", m.cgroup_usage.map(|v| v as f64), None);
        if let (true, Some(p)) = (due.has("system.memory.pressure"), &m.pressure) {
            super::cpu::psi_samples("system.memory.pressure", p, out);
        }
        Ok(())
    }
}
