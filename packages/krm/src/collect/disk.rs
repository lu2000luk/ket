//! `disk`: filesystem space and inodes per mount (filters `mounts`, `fs_types`), IO per device (filter `devices`).

use std::collections::HashSet;
use std::sync::{Arc, Mutex, PoisonError, mpsc};
use std::thread;
use std::time::Duration;

use super::host::{FsUsage, Host, Mount};
use super::{CollectError, Collector, Due, Sample, cap, note};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

pub struct DiskCollector {
    host: Arc<dyn Host>,
    mounts: Filter,
    fs_types: Filter,
    devices: Filter,
    max: usize,
    /// Mountpoints whose `statvfs` has not returned yet (a hard-mounted NFS/CIFS share whose server is gone).
    hung: Arc<Mutex<HashSet<String>>>,
    probe_timeout: Duration,
}

/// shortcut: fixed per-mount timeout, make it a collector setting if slow local disks ever hit it.
const PROBE_TIMEOUT: Duration = Duration::from_secs(2);

impl DiskCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        Self {
            host,
            mounts: rc.filter("mounts"),
            fs_types: rc.filter("fs_types"),
            devices: rc.filter("devices"),
            max: rc.max_items,
            hung: Arc::default(),
            probe_timeout: PROBE_TIMEOUT,
        }
    }

    /// `fs_usage` on its own thread with a timeout: `statvfs` on a dead hard mount blocks in the kernel forever.
    /// A mount stays skipped until its stuck call returns, so at most one thread per mount is ever parked.
    fn probe(&self, m: &Mount) -> Option<FsUsage> {
        let lock = || self.hung.lock().unwrap_or_else(PoisonError::into_inner);
        if !lock().insert(m.mountpoint.clone()) {
            return None;
        }
        let (tx, rx) = mpsc::channel();
        let (host, mount, hung) = (self.host.clone(), m.clone(), self.hung.clone());
        let spawned = thread::Builder::new().name("krm-statfs".into()).spawn(move || {
            let r = host.fs_usage(&mount);
            hung.lock().unwrap_or_else(PoisonError::into_inner).remove(&mount.mountpoint);
            let _ = tx.send(r);
        });
        if spawned.is_err() {
            lock().remove(&m.mountpoint);
            return None;
        }
        rx.recv_timeout(self.probe_timeout).ok()?.ok()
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
        let (mut first_err, mut cut) = (None, None);
        // IO first: it never touches mounts, so a hung share cannot delay it
        if due.any(IO) {
            match self.host.disk_io() {
                Ok(all) => {
                    let mut devs: Vec<_> = all.into_iter().filter(|d| self.devices.allows(&d.device)).collect();
                    let how = "filter with devices, or raise collectors.disk.max_items";
                    note(&mut cut, cap(&mut devs, self.max, "devices", how));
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
                Err(e) => first_err = Some(e),
            }
        }
        if due.any(USAGE) {
            match self.host.mounts() {
                Ok(all) => {
                    let mut mounts: Vec<_> = all
                        .into_iter()
                        .filter(|m| self.mounts.allows(&m.mountpoint) && self.fs_types.allows(&m.fstype))
                        .collect();
                    let how = "filter with mounts or fs_types, or raise collectors.disk.max_items";
                    note(&mut cut, cap(&mut mounts, self.max, "mounts", how));
                    for m in mounts {
                        // one unreadable or hung mount (a stale NFS share, a permission) must not hide the others
                        let Some(u) = self.probe(&m) else { continue };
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
                Err(e) => first_err = first_err.or(Some(e)),
            }
        }
        match first_err {
            Some(e) if out.is_empty() => Err(e),
            _ => cut.map_or(Ok(()), Err),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::super::host::{CpuStat, DiskIo, Fds, MemStat, NetIo, R, Temp, Uptime};
    use super::*;

    /// `/nfs` blocks in `fs_usage` until the test releases it; `/` answers at once.
    struct Hanging(Mutex<Option<mpsc::Receiver<()>>>);

    fn mount(p: &str) -> Mount {
        Mount { device: p.into(), mountpoint: p.into(), fstype: "ext4".into() }
    }

    impl Host for Hanging {
        fn cpu(&self) -> R<CpuStat> {
            unimplemented!()
        }
        fn memory(&self) -> R<MemStat> {
            unimplemented!()
        }
        fn mounts(&self) -> R<Vec<Mount>> {
            Ok(vec![mount("/nfs"), mount("/")])
        }
        fn fs_usage(&self, m: &Mount) -> R<FsUsage> {
            if m.mountpoint == "/nfs" {
                let rx = self.0.lock().unwrap().take().expect("a second call while the first still hangs");
                let _ = rx.recv();
            }
            Ok(FsUsage { total: 100, free: 40, avail: 30, ..FsUsage::default() })
        }
        fn disk_io(&self) -> R<Vec<DiskIo>> {
            Ok(vec![DiskIo { device: "sda".into(), read_bytes: 1, write_bytes: 2, ..DiskIo::default() }])
        }
        fn net_io(&self) -> R<Vec<NetIo>> {
            unimplemented!()
        }
        fn uptime(&self) -> R<Uptime> {
            unimplemented!()
        }
        fn temperatures(&self) -> R<Vec<Temp>> {
            unimplemented!()
        }
        fn fds(&self) -> R<Fds> {
            unimplemented!()
        }
    }

    fn mountpoints(out: &[Sample]) -> HashSet<String> {
        out.iter()
            .filter(|s| s.metric == "system.filesystem.usage")
            .filter_map(|s| s.labels.iter().find(|(k, _)| k == "mountpoint").map(|(_, v)| v.clone()))
            .collect()
    }

    #[test]
    fn a_hung_mount_does_not_stop_the_others() {
        let (release, rx) = mpsc::channel();
        let fake = Arc::new(Hanging(Mutex::new(Some(rx))));
        let mut c = DiskCollector {
            host: fake.clone(),
            mounts: Filter::all(),
            fs_types: Filter::all(),
            devices: Filter::all(),
            max: 0,
            hung: Arc::default(),
            probe_timeout: Duration::from_millis(200),
        };
        let due = Due::from_names(["system.filesystem.usage", "system.disk.io"]);
        for _ in 0..2 {
            // the second run skips /nfs at once instead of starting another blocked call
            let mut out = Vec::new();
            c.collect(&due, &mut out).unwrap();
            assert_eq!(mountpoints(&out), HashSet::from(["/".to_string()]));
            assert!(out.iter().any(|s| s.metric == "system.disk.io"));
        }
        release.send(()).unwrap();
        while c.hung.lock().unwrap().contains("/nfs") {
            thread::yield_now();
        }
        c.probe_timeout = Duration::from_secs(60);
        // the share answers again, so it is collected again (a released receiver lets the next call return)
        let (tx, rx) = mpsc::channel();
        tx.send(()).unwrap();
        *fake.0.lock().unwrap() = Some(rx);
        let mut out = Vec::new();
        c.collect(&due, &mut out).unwrap();
        assert_eq!(mountpoints(&out), HashSet::from(["/".to_string(), "/nfs".to_string()]));
    }
}
