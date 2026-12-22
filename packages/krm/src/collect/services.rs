//! `systemd` (unit states, restarts, failed units, through `systemctl show`) and `windows_services` (26 §4.3).

use std::sync::Arc;
use std::time::Duration;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample, States, cap};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

#[derive(Debug, Clone, Default, PartialEq)]
struct Unit {
    id: String,
    load: String,
    active: String,
    sub: String,
    restarts: Option<u64>,
}

/// `systemctl show --property=…`: blocks of `Key=value` lines, one block per unit, a blank line between them.
fn parse_show(src: &str) -> Vec<Unit> {
    src.replace("\r\n", "\n")
        .split("\n\n")
        .filter_map(|block| {
            let mut u = Unit::default();
            for (k, v) in block.lines().filter_map(|l| l.split_once('=')) {
                match k {
                    "Id" => u.id = v.into(),
                    "LoadState" => u.load = v.into(),
                    "ActiveState" => u.active = v.into(),
                    "SubState" => u.sub = v.into(),
                    "NRestarts" => u.restarts = v.parse().ok(),
                    _ => {}
                }
            }
            (!u.id.is_empty()).then_some(u)
        })
        .collect()
}

pub struct SystemdCollector {
    host: Arc<dyn Host>,
    units: Filter,
    /// What systemctl is asked for: `*.service`, or every unit when the include list names other kinds.
    pattern: &'static str,
    max: usize,
    timeout: Duration,
    states: States,
}

impl SystemdCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        let include = rc.options.systemd.filters.get("units").and_then(|f| f.include.as_ref());
        let services_only = include.is_none_or(|i| !i.is_empty() && i.iter().all(|p| p.ends_with(".service")));
        Self {
            host,
            units: rc.filter("units"),
            pattern: if services_only { "*.service" } else { "*" },
            max: rc.max_items,
            // before the deadline, so the reason still gets reported
            timeout: rc.deadline.duration() * 9 / 10,
            states: States::default(),
        }
    }
}

impl Collector for SystemdCollector {
    fn name(&self) -> &'static str {
        "systemd"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let props = "--property=Id,LoadState,ActiveState,SubState,NRestarts";
        let text =
            self.host.command(&["systemctl", "show", props, "--no-pager", "--all", self.pattern], self.timeout)?;
        let mut units = parse_show(&text);
        // named by another unit, but no such file
        units.retain(|u| u.load != "not-found" && self.units.allows(&u.id));
        units.sort_by(|a, b| (a.active != "failed", &a.id).cmp(&(b.active != "failed", &b.id)));
        units.dedup_by(|a, b| a.id == b.id);
        if due.has("krm.systemd.units.failed") {
            let failed = units.iter().filter(|u| u.active == "failed").count();
            out.push(Sample::new("krm.systemd.units.failed", failed as f64));
        }
        let cut = cap(&mut units, self.max, "units", "filter with units, or raise collectors.systemd.max_items");
        for u in units {
            let s = |metric: &'static str, v: f64| Sample::new(metric, v).label("unit", u.id.clone());
            if due.has("krm.systemd.unit.state") {
                let names = ["state", "sub_state"];
                self.states.emit_all(s("krm.systemd.unit.state", 1.0), &u.id, &names, &[&u.active, &u.sub], out);
            }
            if let (true, Some(n)) = (due.has("krm.systemd.unit.restarts"), u.restarts) {
                out.push(s("krm.systemd.unit.restarts", n as f64));
            }
        }
        if due.has("krm.systemd.unit.state") {
            self.states.forget_unseen();
        }
        cut.map_or(Ok(()), Err)
    }
}

pub struct WindowsServicesCollector {
    host: Arc<dyn Host>,
    services: Filter,
    max: usize,
    states: States,
}

impl WindowsServicesCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self { host, services: rc.filter("services"), max: rc.max_items, states: States::default() }
    }
}

impl Collector for WindowsServicesCollector {
    fn name(&self) -> &'static str {
        "windows_services"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let mut all = self.host.windows_services()?;
        all.retain(|s| self.services.allows(&s.name));
        // auto-start services first: the ones worth an alert stay inside the cap
        all.sort_by(|a, b| (!a.auto_start, &a.name).cmp(&(!b.auto_start, &b.name)));
        let how = "filter with services, or raise collectors.windows_services.max_items";
        let cut = cap(&mut all, self.max, "services", how);
        for svc in all {
            let s = |metric: &'static str, v: f64| Sample::new(metric, v).label("service", svc.name.clone());
            if due.has("krm.windows.service.state") {
                self.states.emit(s("krm.windows.service.state", 1.0), &svc.name, &svc.state, out);
            }
            if due.has("krm.windows.service.up") && svc.auto_start {
                out.push(s("krm.windows.service.up", f64::from(u8::from(svc.state == "running"))));
            }
        }
        if due.has("krm.windows.service.state") {
            self.states.forget_unseen();
        }
        cut.map_or(Ok(()), Err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn systemctl_show_blocks() {
        let u = parse_show(
            "Id=nginx.service\nNRestarts=2\nLoadState=loaded\nActiveState=active\nSubState=running\n\n\
             Id=gone.service\nLoadState=not-found\nActiveState=inactive\nSubState=dead\n",
        );
        assert_eq!(u.len(), 2);
        assert_eq!((u[0].restarts, u[0].sub.as_str(), u[1].load.as_str()), (Some(2), "running", "not-found"));
        assert!(parse_show("\n").is_empty());
    }
}
