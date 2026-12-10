//! `disk`: filesystem space and inodes per mount (filters `mounts`, `fs_types`), IO per device (filter `devices`).

use std::sync::Arc;

use super::host::Host;
use super::{CollectError, Collector, Due, Sample, cap};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

pub struct DiskCollector {
    host: Arc<dyn Host>,
    mounts: Filter,
    fs_types: Filter,
    devices: Filter,
    max: usize,
}

impl DiskCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self {
            host,
            mounts: rc.filter("mounts"),
            fs_types: rc.filter("fs_types"),
            devices: rc.filter("devices"),
            max: rc.max_items,
        }
    }
}

const USAGE: &[&str] = &["system.filesystem.usage", "system.filesystem.utilization", "system.filesystem.inodes.usage"];
const IO: &[&str] =
    &["system.disk.io", "system.disk.operations", "system.disk.io_time", "system.disk.pending_operations"];

impl Collector for DiskCollector {
    fn name(&self) -> &'static str {
        "disk"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let mut first_err = None;
        if due.any(USAGE) {
            match self.host.mounts() {
                Ok(all) => {
                    let mut mounts: Vec<_> = all
                        .into_iter()
                        .filter(|m| self.mounts.allows(&m.mountpoint) && self.fs_types.allows(&m.fstype))
                        .collect();
                    cap(&mut mounts, self.max);
                    for m in mounts {
                        // one unreadable mount (a stale NFS share, a permission) must not hide the others
                        let Ok(u) = self.host.fs_usage(&m) else { continue };
                        if u.total == 0 {
                            continue;
                        }
                        let s = |metric: &'static str, v: f64| {
                            Sample::new(metric, v)
                                .label("device", m.device.clone())
                                .label("mountpoint", m.mountpoint.clone())
                                .label("type", m.fstype.clone())
                        };
                        let used = u.total.saturating_sub(u.free);
                        if due.has("system.filesystem.usage") {
                            out.push(s("system.filesystem.usage", used as f64).label("state", "used"));
                            out.push(s("system.filesystem.usage", u.avail as f64).label("state", "free"));
                            out.push(
                                s("system.filesystem.usage", u.free.saturating_sub(u.avail) as f64)
                                    .label("state", "reserved"),
                            );
                        }
                        if due.has("system.filesystem.utilization") && used + u.avail > 0 {
                            out.push(s("system.filesystem.utilization", used as f64 / (used + u.avail) as f64));
                        }
                        if let (true, Some(t), Some(f)) =
                            (due.has("system.filesystem.inodes.usage"), u.inodes_total, u.inodes_free)
                            && t > 0
                        {
                            out.push(
                                s("system.filesystem.inodes.usage", t.saturating_sub(f) as f64).label("state", "used"),
                            );
                            out.push(s("system.filesystem.inodes.usage", f as f64).label("state", "free"));
                        }
                    }
                }
                Err(e) => first_err = Some(e),
            }
        }
        if due.any(IO) {
            match self.host.disk_io() {
                Ok(all) => {
                    let mut devs: Vec<_> = all.into_iter().filter(|d| self.devices.allows(&d.device)).collect();
                    cap(&mut devs, self.max);
                    for d in devs {
                        let s = |metric: &'static str, v: f64| Sample::new(metric, v).label("device", d.device.clone());
                        if due.has("system.disk.io") {
                            out.push(s("system.disk.io", d.read_bytes as f64).label("direction", "read"));
                            out.push(s("system.disk.io", d.write_bytes as f64).label("direction", "write"));
                        }
                        if let (true, Some(r), Some(w)) = (due.has("system.disk.operations"), d.read_ops, d.write_ops) {
                            out.push(s("system.disk.operations", r as f64).label("direction", "read"));
                            out.push(s("system.disk.operations", w as f64).label("direction", "write"));
                        }
                        if let (true, Some(t)) = (due.has("system.disk.io_time"), d.io_time_ms) {
                            out.push(s("system.disk.io_time", t as f64 / 1000.0));
                        }
                        if let (true, Some(q)) = (due.has("system.disk.pending_operations"), d.in_flight) {
                            out.push(s("system.disk.pending_operations", q as f64));
                        }
                    }
                }
                Err(e) => first_err = first_err.or(Some(e)),
            }
        }
        match first_err {
            Some(e) if out.is_empty() => Err(e),
            _ => Ok(()),
        }
    }
}
