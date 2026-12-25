//! `process_watch`: processes watched by name (26 §4.4). Every matcher a watch sets must match; restarts are matching
//! processes that ended and were replaced.

use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

use super::host::{Host, Proc, ProcWant};
use super::processes::{CpuShares, emit_io};
use super::selfmon::Stats;
use super::{CollectError, Collector, Due, Sample, cap, containerd, note};
use crate::config::server::{ResolvedCollector, WatchAggregate};
use crate::filter::Filter;

/// Metrics whose reads [`Host::process_detail`] does.
const DETAIL: &[&str] = &["krm.watch.open_file_descriptor.count", "krm.watch.disk.io"];

struct Watch {
    name: String,
    each: bool,
    alert_if_absent: bool,
    exe: Option<Filter>,
    proc_name: Option<Filter>,
    cmdline: Option<Filter>,
    user: Option<Filter>,
    unit: Option<Filter>,
    container: Option<Filter>,
    pidfile: Option<String>,
    /// Matching processes of the last run: `(pid, start)` → bytes read and written then.
    prev: Option<BTreeMap<(u32, u64), (u64, u64)>>,
    /// Processes that ended and have not been replaced yet.
    lost: usize,
    restarts: u64,
    /// IO of all matching processes since KRM started, processes that ended included.
    io: (u64, u64),
}

pub struct WatchCollector {
    host: Arc<dyn Host>,
    stats: Arc<Stats>,
    watches: Vec<Watch>,
    max_each: usize,
    want: ProcWant,
    shares: CpuShares,
}

impl WatchCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector, stats: Arc<Stats>) -> Self {
        // an invalid pattern never gets here (validated); if one did, its watch would match nothing
        let filter = |p: &Option<String>| {
            p.as_ref().map(|p| Filter::new(&[p.as_str()], &[]).unwrap_or_else(|_| Filter::new(&[""], &[]).unwrap()))
        };
        let watches: Vec<Watch> = rc
            .options
            .process_watch
            .watches
            .iter()
            .map(|w| Watch {
                name: w.name.clone(),
                each: w.aggregate == WatchAggregate::Each,
                alert_if_absent: w.alert_if_absent,
                exe: filter(&w.r#match.exe),
                proc_name: filter(&w.r#match.name),
                cmdline: filter(&w.r#match.cmdline),
                user: filter(&w.r#match.user),
                unit: filter(&w.r#match.systemd_unit),
                container: filter(&w.r#match.container),
                pidfile: w.r#match.pidfile.clone(),
                prev: None,
                lost: 0,
                restarts: 0,
                io: (0, 0),
            })
            .collect();
        let want = ProcWant {
            cmdline: watches.iter().any(|w| w.exe.is_some() || w.cmdline.is_some()),
            cgroup: watches.iter().any(|w| w.unit.is_some() || w.container.is_some()),
        };
        Self { host, stats, watches, max_each: rc.max_items, want, shares: CpuShares::default() }
    }
}

/// The systemd units of a `/proc/<pid>/cgroup` text (`0::/system.slice/nginx.service`).
fn units(cgroup: &str) -> impl Iterator<Item = &str> {
    cgroup.lines().filter_map(|l| l.splitn(3, ':').nth(2)).flat_map(|p| p.split('/')).filter(|p| p.contains('.'))
}

impl Watch {
    fn matches(&self, p: &Proc, pid: Option<u32>, containers: &HashMap<String, String>) -> bool {
        let ok = |f: &Option<Filter>, test: &dyn Fn(&Filter) -> bool| f.as_ref().is_none_or(test);
        let cgroup = p.cgroup.as_deref().unwrap_or("");
        (self.pidfile.is_none() || pid == Some(p.pid))
            && ok(&self.proc_name, &|f| f.allows(&p.name))
            && ok(&self.user, &|f| p.user.as_deref().is_some_and(|u| f.allows(u)))
            && ok(&self.exe, &|f| {
                p.exe.as_deref().is_some_and(|e| f.allows(e) || f.allows(e.rsplit(['/', '\\']).next().unwrap_or(e)))
            })
            && ok(&self.cmdline, &|f| !p.cmdline.is_empty() && f.allows(&p.cmdline.join(" ")))
            && ok(&self.unit, &|f| {
                units(cgroup).any(|u| f.allows(u) || u.strip_suffix(".service").is_some_and(|u| f.allows(u)))
            })
            && ok(&self.container, &|f| {
                containerd::id_in(cgroup).and_then(|id| containers.get(id)).is_some_and(|n| f.allows(n))
            })
    }

    /// Restarts and summed IO against the previous run.
    fn track(&mut self, procs: &[Proc]) {
        let empty = BTreeMap::new();
        let prev = self.prev.as_ref().unwrap_or(&empty);
        let mut now = BTreeMap::new();
        for p in procs {
            let key = (p.pid, p.start);
            let before = prev.get(&key).copied().unwrap_or((0, 0));
            // not read this run: unchanged
            let io = (p.read_bytes.unwrap_or(before.0), p.write_bytes.unwrap_or(before.1));
            self.io.0 += io.0.saturating_sub(before.0);
            self.io.1 += io.1.saturating_sub(before.1);
            now.insert(key, io);
        }
        if self.prev.is_some() {
            self.lost += prev.keys().filter(|k| !now.contains_key(k)).count();
            let new = now.keys().filter(|k| !prev.contains_key(k)).count();
            let replaced = self.lost.min(new);
            self.lost -= replaced;
            self.restarts += replaced as u64;
        }
        self.prev = Some(now);
    }
}

impl Collector for WatchCollector {
    fn name(&self) -> &'static str {
        "process_watch"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let table = self.host.processes(self.want)?;
        let shares = self.shares.next(&table);
        let containers = self.stats.containers.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let mut why = None;
        for w in &mut self.watches {
            if (w.unit.is_some() || w.container.is_some()) && table.procs.iter().all(|p| p.cgroup.is_none()) {
                note(
                    &mut why,
                    CollectError::Unavailable(format!(
                        "watch {:?}: systemd_unit and container matching read Linux cgroups; match on name or exe here",
                        w.name
                    )),
                );
                continue;
            }
            if w.container.is_some() && containers.is_none() {
                note(
                    &mut why,
                    CollectError::Unavailable(format!(
                        "watch {:?}: container names are not known yet (they come from the containers collector)",
                        w.name
                    )),
                );
                continue;
            }
            let pid = match w.pidfile.as_deref().map(|f| (f, self.host.read_file(f))) {
                // no pidfile: the process is not running
                None | Some((_, Err(CollectError::Unavailable(_)))) => None,
                Some((_, Ok(text))) => text.split_whitespace().next().and_then(|p| p.parse().ok()),
                Some((f, Err(e))) => {
                    note(
                        &mut why,
                        match e {
                            CollectError::PermissionDenied(_) => CollectError::PermissionDenied(format!(
                                "watch {:?}: cannot read {f}: let the krm user read it, or reinstall with `krm service \
                             install --run-as root`",
                                w.name
                            )),
                            e => CollectError::Failed(format!("watch {:?}: {f}: {e}", w.name)),
                        },
                    );
                    continue;
                }
            };
            let none = HashMap::new();
            let names = containers.as_ref().unwrap_or(&none);
            let mut procs: Vec<Proc> =
                table.procs.iter().filter(|p| p.state != "zombie" && w.matches(p, pid, names)).cloned().collect();
            if due.any(DETAIL) {
                for p in &mut procs {
                    if let Err(e) = self.host.process_detail(p) {
                        note(&mut why, e);
                    }
                }
            }
            w.track(&procs);
            let base = |metric: &'static str, v: f64| Sample::new(metric, v).label("watch", w.name.clone());
            for (metric, v) in [
                ("krm.watch.up", f64::from(u8::from(!procs.is_empty()))),
                ("krm.watch.processes", procs.len() as f64),
                ("krm.watch.restarts", w.restarts as f64),
            ] {
                if due.has(metric) {
                    let s = base(metric, v);
                    let absent = metric == "krm.watch.up" && w.alert_if_absent;
                    out.push(if absent { s.label("alert_if_absent", "true") } else { s });
                }
            }
            let cpu = |p: &Proc| shares.as_ref().and_then(|s| s.get(&p.pid)).map(|(v, _)| *v);
            let mut emit = |procs: &[Proc], io: (Option<u64>, Option<u64>), s: &dyn Fn(&'static str, f64) -> Sample| {
                for (metric, v) in [
                    ("krm.watch.cpu.utilization", procs.iter().map(cpu).sum::<Option<f64>>()),
                    ("krm.watch.memory.usage", Some(procs.iter().map(|p| p.rss as f64).sum())),
                    ("krm.watch.thread.count", procs.iter().map(|p| p.threads.map(|v| v as f64)).sum()),
                    // a partial sum would look like fewer open files
                    ("krm.watch.open_file_descriptor.count", procs.iter().map(|p| p.fds.map(|v| v as f64)).sum()),
                    ("krm.watch.uptime", procs.iter().map(|p| p.uptime_s).max_by(f64::total_cmp)),
                ] {
                    if let (true, Some(v)) = (due.has(metric), v) {
                        out.push(s(metric, v));
                    }
                }
                if due.has("krm.watch.disk.io") {
                    emit_io(|v| s("krm.watch.disk.io", v), io.0, io.1, out);
                }
            };
            if w.each {
                let what = format!("processes of watch {:?}", w.name);
                let how = "use aggregate \"sum\", narrow its match, or raise collectors.process_watch.max_items";
                note(&mut why, cap(&mut procs, self.max_each, &what, how));
                for p in &procs {
                    emit(std::slice::from_ref(p), (p.read_bytes, p.write_bytes), &|m, v| {
                        base(m, v).label("process.pid", p.pid.to_string()).label("process.name", p.name.clone())
                    });
                }
            } else if !procs.is_empty() {
                let known = procs.iter().all(|p| p.read_bytes.is_some());
                emit(&procs, (known.then_some(w.io.0), known.then_some(w.io.1)), &base);
            }
        }
        why.map_or(Ok(()), Err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn units_of_a_cgroup_path() {
        let v2 = "0::/system.slice/nginx.service\n";
        assert_eq!(units(v2).collect::<Vec<_>>(), ["system.slice", "nginx.service"]);
        let v1 = "12:cpu,cpuacct:/\n1:name=systemd:/user.slice/user-1000.slice/session-2.scope\n";
        assert_eq!(units(v1).last(), Some("session-2.scope"));
    }
}
