//! `processes`: the processes using most CPU and most memory, and how many processes are in each state (26 §4.3).

use std::collections::HashMap;
use std::sync::Arc;

use super::host::{Host, Proc, ProcTable, ProcWant};
use super::{CollectError, Collector, Due, Sample, States, redact};
use crate::config::server::{CmdlineMode, ResolvedCollector};
use crate::filter::Filter;

const DEFAULT_TOP_N: u32 = 10;
const STATE_NAMES: &[&str] = &["running", "sleeping", "blocked", "idle", "stopped", "zombie"];
/// Metrics whose reads [`Host::process_detail`] does.
const DETAIL: &[&str] = &["process.open_file_descriptor.count", "process.disk.io", "process.info"];

type CpuSeconds = HashMap<(u32, u64), f64>;

/// Share of the machine's CPU time each process used since the previous table.
#[derive(Default)]
pub(crate) struct CpuShares {
    /// When the previous table was read, and the CPU seconds of each `(pid, start)` then.
    prev: Option<(f64, CpuSeconds)>,
}

impl CpuShares {
    /// By pid; `None` on the first table (or when the clock did not move). A process that started in between counts
    /// from 0 and is listed in the second value.
    pub fn next(&mut self, t: &ProcTable) -> Option<HashMap<u32, (f64, bool)>> {
        let now: CpuSeconds = t.procs.iter().map(|p| ((p.pid, p.start), p.cpu_s)).collect();
        let (at, prev) = self.prev.replace((t.at_s, now))?;
        let budget = (t.at_s - at) * t.cpus.max(1) as f64;
        (budget > 0.0).then(|| {
            let share = |p: &Proc| {
                let before = prev.get(&(p.pid, p.start));
                (((p.cpu_s - before.unwrap_or(&0.0)) / budget).clamp(0.0, 1.0), before.is_none())
            };
            t.procs.iter().map(|p| (p.pid, share(p))).collect()
        })
    }
}

pub struct ProcessesCollector {
    host: Arc<dyn Host>,
    names: Filter,
    exes: Filter,
    cmdlines: Filter,
    users: Filter,
    max: usize,
    cmdline: CmdlineMode,
    shares: CpuShares,
    states: States,
}

impl ProcessesCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector) -> Self {
        let opts = &rc.options.processes;
        Self {
            host,
            names: rc.filter("processes"),
            exes: rc.filter("exes"),
            cmdlines: rc.filter("cmdlines"),
            users: rc.filter("users"),
            max: opts.top_n.unwrap_or(DEFAULT_TOP_N) as usize,
            cmdline: opts.cmdline.unwrap_or_default(),
            shares: CpuShares::default(),
            states: States::default(),
        }
    }

    fn allows(&self, p: &Proc) -> bool {
        self.names.allows(&p.name)
            && self.users.allows(p.user.as_deref().unwrap_or(""))
            && self.exes.allows(p.exe.as_deref().unwrap_or(""))
            && (self.cmdlines.is_all() || self.cmdlines.allows(&p.cmdline.join(" ")))
    }
}

pub(crate) fn emit_io(s: impl Fn(f64) -> Sample, read: Option<u64>, write: Option<u64>, out: &mut Vec<Sample>) {
    for (dir, v) in [("read", read), ("write", write)] {
        if let Some(v) = v {
            out.push(s(v as f64).label("direction", dir));
        }
    }
}

impl Collector for ProcessesCollector {
    fn name(&self) -> &'static str {
        "processes"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let want = ProcWant { cmdline: !self.exes.is_all() || !self.cmdlines.is_all(), cgroup: false };
        let table = self.host.processes(want)?;
        if due.has("system.process.count") {
            for state in STATE_NAMES {
                let n = table.procs.iter().filter(|p| p.state == *state).count();
                out.push(Sample::new("system.process.count", n as f64).label("state", *state));
            }
        }
        let shares = self.shares.next(&table);
        // a process first seen now waits for the next run: series of processes that live for seconds would fill the
        // series cap
        let known = |p: &Proc| shares.as_ref().is_none_or(|s| s.get(&p.pid).is_some_and(|(_, new)| !new));
        let cpu = |p: &Proc| shares.as_ref().and_then(|s| s.get(&p.pid)).map(|(v, _)| *v);
        let all: Vec<&Proc> = table.procs.iter().filter(|p| known(p) && self.allows(p)).collect();
        let mut by_cpu = all.clone();
        by_cpu.sort_by(|a, b| cpu(b).unwrap_or(0.0).total_cmp(&cpu(a).unwrap_or(0.0)).then(a.pid.cmp(&b.pid)));
        // idle processes are not "top by CPU"
        let mut top: Vec<&Proc> = by_cpu.into_iter().filter(|p| cpu(p) > Some(0.0)).take(self.max).collect();
        let mut by_mem = all;
        by_mem.sort_by(|a, b| b.rss.cmp(&a.rss).then(a.pid.cmp(&b.pid)));
        for p in by_mem.into_iter().take(self.max) {
            if !top.iter().any(|t| t.pid == p.pid) {
                top.push(p);
            }
        }

        let mut denied = None;
        for p in top {
            let mut p = p.clone();
            if due.any(DETAIL)
                && let Err(e) = self.host.process_detail(&mut p)
            {
                denied = Some(e);
            }
            let s = |metric: &'static str, v: f64| {
                let s = Sample::new(metric, v).label("process.pid", p.pid.to_string()).label("process.name", &*p.name);
                s.label("process.owner", p.user.clone().unwrap_or_default())
            };
            for (metric, v) in [
                ("process.cpu.utilization", cpu(&p)),
                ("process.cpu.time", Some(p.cpu_s)),
                ("process.memory.usage", Some(p.rss as f64)),
                ("process.memory.virtual", Some(p.virt as f64)),
                ("process.thread.count", p.threads.map(|v| v as f64)),
                ("process.open_file_descriptor.count", p.fds.map(|v| v as f64)),
                ("process.uptime", Some(p.uptime_s)),
            ] {
                if let (true, Some(v)) = (due.has(metric), v) {
                    out.push(s(metric, v));
                }
            }
            if due.has("process.disk.io") {
                emit_io(|v| s("process.disk.io", v), p.read_bytes, p.write_bytes, out);
            }
            if due.has("process.info") {
                let mut info = s("process.info", 1.0);
                if let Some(exe) = &p.exe {
                    info = info.label("process.executable.path", exe.clone());
                }
                let line = match self.cmdline {
                    CmdlineMode::Off => String::new(),
                    CmdlineMode::Redacted => redact::redact(&p.cmdline),
                    CmdlineMode::Full => redact::full(&p.cmdline),
                };
                if !line.is_empty() {
                    info = info.label("process.command_line", line);
                }
                out.push(info);
            }
            if due.has("krm.process.state") {
                let key = format!("{}:{}", p.pid, p.start);
                self.states.emit(s("krm.process.state", 1.0), &key, &p.state, out);
            }
        }
        if due.has("krm.process.state") {
            self.states.forget_unseen();
        }
        denied.map_or(Ok(()), Err)
    }
}
