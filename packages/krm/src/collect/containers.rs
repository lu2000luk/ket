//! `containers`: Docker, Podman and containerd containers (26 §4.3). Engines are asked over their API
//! ([`super::docker`]), containerd through its state directory and cgroup v2 ([`super::containerd`]). The listed
//! containers are filtered and capped before anything is read per container.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::Arc;
use std::time::{Duration, Instant};

use super::docker::{Endpoint, Engine, Inspect, default_endpoints};
use super::host::Host;
use super::selfmon::Stats;
use super::{CollectError, Collector, Due, Sample, States, cap, containerd, note, processes::emit_io};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

/// Metrics that need a fresh `inspect` in every run.
const INSPECT: &[&str] = &["container.restarts", "container.healthy", "krm.container.state"];
/// Metrics that use the start time and the limits, which `docker restart` and `docker update` change.
const FROM_INSPECT: &[&str] = &["container.uptime", "container.memory.limit", "container.cpu.utilization"];
const INSPECT_AGE: Duration = Duration::from_secs(30);

fn stale(due: &Due, age: Duration) -> bool {
    due.any(INSPECT) || (due.any(FROM_INSPECT) && age >= INSPECT_AGE)
}

/// One container, before its usage is read.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Container {
    /// The full id.
    pub id: String,
    pub name: String,
    pub image: String,
    pub runtime: &'static str,
    pub pod: Option<String>,
    pub namespace: Option<String>,
    pub labels: BTreeMap<String, String>,
    pub state: String,
    pub healthy: Option<bool>,
    pub restarts: Option<u64>,
    pub uptime_s: Option<f64>,
    pub cpu_limit: Option<f64>,
    pub mem_limit: Option<u64>,
}

/// Cumulative counters and current memory of a running container.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Usage {
    /// When it was read (a steady clock in seconds).
    pub at_s: Option<f64>,
    pub cpu_s: Option<f64>,
    /// CPUs of the machine.
    pub cpus: Option<u64>,
    pub mem: Option<u64>,
    pub mem_cache: Option<u64>,
    pub read: Option<u64>,
    pub write: Option<u64>,
    pub rx: Option<u64>,
    pub tx: Option<u64>,
}

enum Source {
    Engine(Engine),
    Containerd(containerd::Task),
}

pub struct ContainersCollector {
    host: Arc<dyn Host>,
    stats: Arc<Stats>,
    /// Set in the config; empty looks for the usual sockets every run.
    sockets: Vec<Endpoint>,
    names: Filter,
    images: Filter,
    labels: Filter,
    /// Container labels that become series labels.
    keep_labels: Option<Filter>,
    max: usize,
    deadline: Duration,
    inspected: HashMap<String, (Instant, Inspect)>,
    /// id → time and CPU seconds of the last run
    cpu: HashMap<String, (f64, f64)>,
    containerd: containerd::Restarts,
    states: States,
}

impl ContainersCollector {
    pub fn new(host: Arc<dyn Host>, rc: &ResolvedCollector, stats: Arc<Stats>) -> Self {
        let opts = &rc.options.containers;
        Self {
            host,
            stats,
            sockets: opts.sockets.iter().filter_map(|s| Endpoint::parse(s).ok()).collect(),
            names: rc.filter("containers"),
            images: rc.filter("images"),
            labels: rc.filter("labels"),
            keep_labels: (!opts.labels.is_empty()).then(|| Filter::new(&opts.labels, &[]).unwrap_or_default()),
            max: rc.max_items,
            deadline: rc.deadline.duration(),
            inspected: HashMap::new(),
            cpu: HashMap::new(),
            containerd: containerd::Restarts::default(),
            states: States::default(),
        }
    }

    /// Every container of every source, and why a source could not be read. The engines are asked at the same time with
    /// part of the deadline, so one that never answers leaves the others.
    async fn list(&mut self) -> (Vec<(Container, Source)>, Option<CollectError>) {
        let endpoints =
            if self.sockets.is_empty() { default_endpoints(self.host.root()) } else { self.sockets.clone() };
        let share = self.deadline * 2 / 5;
        let asked: Vec<_> =
            endpoints.into_iter().map(|ep| tokio::spawn(async move { Engine::open(&ep, share).await })).collect();
        let (mut all, mut why, mut answered) = (Vec::new(), None, false);
        for job in asked {
            match job.await.unwrap_or_else(|e| Err(CollectError::Failed(e.to_string()))) {
                Ok((engine, list)) => {
                    answered = true;
                    all.extend(list.into_iter().map(|c| (c, Source::Engine(engine.clone()))));
                }
                // a default socket that is not there is not a problem; one named in the config is
                Err(CollectError::Unavailable(_)) if self.sockets.is_empty() => {}
                Err(e) => note(&mut why, e),
            }
        }
        if let Some(root) = self.host.root() {
            let (tasks, failed) = containerd::list(root, &mut self.containerd, answered);
            answered |= !tasks.is_empty();
            all.extend(tasks.into_iter().map(|(c, t)| (c, Source::Containerd(t))));
            note(&mut why, failed);
        }
        // the same socket mounted at two paths
        let mut seen = HashSet::new();
        all.retain(|(c, _)| seen.insert(c.id.clone()));
        if !answered && why.is_none() {
            why = Some(CollectError::Unavailable("no Docker, Podman or containerd found".into()));
        }
        (all, why)
    }

    fn allows(&self, c: &Container) -> bool {
        self.names.allows(&c.name)
            && self.images.allows(&c.image)
            && (self.labels.is_all()
                || self.labels.allows_any(&c.labels.iter().map(|(k, v)| format!("{k}={v}")).collect::<Vec<_>>()))
    }

    /// `inspect` (when it is stale or not known yet) and `stats` of the running engine containers. What an engine has not
    /// answered at `until` is left out.
    async fn read(
        &mut self,
        kept: &mut Vec<(Container, Source)>,
        due: &Due,
        until: Instant,
    ) -> (Vec<Usage>, Option<CollectError>) {
        let mut usages = vec![Usage::default(); kept.len()];
        let mut failed = None;
        let mut gone = HashSet::new();
        let mut waiting: BTreeMap<usize, String> = BTreeMap::new();
        let mut jobs = tokio::task::JoinSet::new();
        for (i, (c, source)) in kept.iter().enumerate() {
            let Source::Engine(engine) = source else { continue };
            let (engine, id, running) = (engine.clone(), c.id.clone(), c.state == "running");
            let inspect = self.inspected.get(&id).is_none_or(|(at, _)| stale(due, at.elapsed()));
            waiting.insert(i, engine.endpoint());
            jobs.spawn(async move {
                let read = async {
                    let details = if inspect { Some(engine.inspect(&id).await?) } else { None };
                    let usage = if running { engine.stats(&id).await? } else { None };
                    Ok::<_, CollectError>((details, usage))
                };
                (i, read.await)
            });
        }
        loop {
            let (i, read) = match tokio::time::timeout_at(until.into(), jobs.join_next()).await {
                Ok(None) => break,
                Ok(Some(Ok(done))) => done,
                Ok(Some(Err(e))) => {
                    failed.get_or_insert(CollectError::Failed(e.to_string()));
                    continue;
                }
                Err(_) => {
                    let from: BTreeSet<&str> = waiting.values().map(String::as_str).collect();
                    failed = Some(CollectError::Failed(format!(
                        "{} containers of {} were not read in time: raise collectors.containers.interval and deadline, \
                         or filter containers",
                        waiting.len(),
                        from.into_iter().collect::<Vec<_>>().join(", ")
                    )));
                    break;
                }
            };
            waiting.remove(&i);
            match read {
                Ok((details, usage)) => {
                    match details {
                        Some(Some(d)) => _ = self.inspected.insert(kept[i].0.id.clone(), (Instant::now(), d)),
                        // removed since the list was read
                        Some(None) => _ = gone.insert(i),
                        None => {}
                    }
                    usages[i] = usage.unwrap_or_default();
                }
                // one is enough: an engine in trouble fails the same way for every container
                Err(e) => _ = failed.get_or_insert(e),
            }
        }
        let mut i = 0;
        kept.retain(|_| {
            i += 1;
            !gone.contains(&(i - 1))
        });
        let mut i = 0;
        usages.retain(|_| {
            i += 1;
            !gone.contains(&(i - 1))
        });
        (usages, failed)
    }
}

impl Collector for ContainersCollector {
    fn name(&self) -> &'static str {
        "containers"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        // the collectors run on blocking threads; this small runtime lives for one run
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
        let until = Instant::now() + self.deadline * 9 / 10;
        let (mut all, mut why) = rt.block_on(self.list());
        if why.is_none() || !all.is_empty() {
            let names = all.iter().map(|(c, _)| (c.id.clone(), c.name.clone())).collect();
            *self.stats.containers.lock().unwrap_or_else(|p| p.into_inner()) = Some(names);
        }
        all.retain(|(c, _)| self.allows(c));
        // running containers first, then a stable order, so the cap always keeps the same ones
        all.sort_by(|(a, _), (b, _)| {
            (a.state != "running", &a.name, &a.id).cmp(&(b.state != "running", &b.name, &b.id))
        });
        let cut = cap(
            &mut all,
            self.max,
            "containers",
            "filter with containers, images or labels, or raise collectors.containers.max_items",
        );
        let (usages, failed) = rt.block_on(self.read(&mut all, due, until));
        // a name lookup that hangs must not hold this run
        rt.shutdown_background();
        note(&mut why, failed);
        let ids: HashSet<&String> = all.iter().map(|(c, _)| &c.id).collect();
        self.inspected.retain(|id, _| ids.contains(id));
        self.cpu.retain(|id, _| ids.contains(id));

        for ((c, source), mut u) in all.into_iter().zip(usages) {
            let mut c = c;
            match &source {
                Source::Engine(_) => {
                    if let Some((_, d)) = self.inspected.get(&c.id) {
                        (c.restarts, c.cpu_limit, c.mem_limit) = (d.restarts, d.cpu_limit, d.mem_limit);
                        c.uptime_s = u.at_s.zip(d.started_s).map(|(now, at)| (now - at).max(0.0));
                    }
                }
                Source::Containerd(task) => match self.host.root().map(|r| containerd::usage(r, task)) {
                    Some(Ok(v)) => u = v,
                    Some(Err(e)) => note(&mut why, e),
                    None => {}
                },
            }
            self.emit(due, &c, &u, out);
        }
        if due.has("krm.container.state") {
            self.states.forget_unseen();
        }
        note(&mut why, cut);
        why.map_or(Ok(()), Err)
    }
}

impl ContainersCollector {
    fn emit(&mut self, due: &Due, c: &Container, u: &Usage, out: &mut Vec<Sample>) {
        let short: String = c.id.chars().take(12).collect();
        let s = |metric: &'static str, v: f64| {
            let mut s = Sample::new(metric, v)
                .label("container.name", c.name.clone())
                .label("container.id", short.clone())
                .label("container.image.name", c.image.clone())
                .label("container.runtime", c.runtime);
            for (k, v) in [("k8s.pod.name", &c.pod), ("k8s.namespace.name", &c.namespace)] {
                if let Some(v) = v {
                    s = s.label(k, v.clone());
                }
            }
            for (k, v) in &c.labels {
                if self.keep_labels.as_ref().is_some_and(|f| f.allows(k)) {
                    s = s.label(&format!("container.label.{k}"), v.clone());
                }
            }
            s
        };
        let used = u.at_s.zip(u.cpu_s).and_then(|(at, cpu)| {
            let (at0, cpu0) = self.cpu.insert(c.id.clone(), (at, cpu))?;
            (at > at0 && cpu >= cpu0).then(|| (cpu - cpu0) / (at - at0))
        });
        let of = c.cpu_limit.or(u.cpus.map(|n| n as f64)).filter(|n| *n > 0.0);
        for (metric, v) in [
            ("container.cpu.time", u.cpu_s),
            ("container.cpu.usage", used),
            ("container.cpu.utilization", used.zip(of).map(|(v, of)| v / of)),
            ("container.memory.usage", u.mem.map(|v| v as f64)),
            ("container.memory.limit", c.mem_limit.map(|v| v as f64)),
            ("container.memory.cache", u.mem_cache.map(|v| v as f64)),
            ("container.uptime", c.uptime_s),
            ("container.restarts", c.restarts.map(|v| v as f64)),
            ("container.healthy", c.healthy.map(|h| f64::from(u8::from(h)))),
        ] {
            if let (true, Some(v)) = (due.has(metric), v) {
                out.push(s(metric, v));
            }
        }
        if due.has("container.disk.io") {
            emit_io(|v| s("container.disk.io", v), u.read, u.write, out);
        }
        if due.has("container.network.io") {
            for (dir, v) in [("receive", u.rx), ("transmit", u.tx)] {
                if let Some(v) = v {
                    out.push(s("container.network.io", v as f64).label("direction", dir));
                }
            }
        }
        if due.has("krm.container.state") {
            self.states.emit(s("krm.container.state", 1.0), &c.id, &c.state, out);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inspect_is_refreshed_for_uptime_and_limits_too() {
        let (now, old) = (Duration::ZERO, INSPECT_AGE);
        let due = |m: &'static str| Due::from_names([m]);
        assert!(stale(&due("container.restarts"), now));
        assert!(!stale(&due("container.uptime"), now) && stale(&due("container.uptime"), old));
        assert!(stale(&due("container.memory.limit"), old));
        assert!(!stale(&due("container.memory.usage"), old), "usage alone needs no inspect");
    }
}
