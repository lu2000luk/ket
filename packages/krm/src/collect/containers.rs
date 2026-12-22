//! `containers`: Docker, Podman and containerd containers (26 §4.3). Engines are asked over their API
//! ([`super::docker`]), containerd through its state directory and cgroup v2 ([`super::containerd`]). The listed
//! containers are filtered and capped before anything is read per container.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use super::docker::{Endpoint, Engine, Inspect, default_endpoints};
use super::host::Host;
use super::selfmon::Stats;
use super::{CollectError, Collector, Due, Sample, States, cap, containerd, processes::emit_io};
use crate::config::server::ResolvedCollector;
use crate::filter::Filter;

/// API calls in flight per engine.
const CONCURRENCY: usize = 16;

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
    inspected: HashMap<String, Inspect>,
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

    /// Every container of every source, and why a source could not be read.
    async fn list(&mut self) -> (Vec<(Container, Source)>, Option<CollectError>) {
        let endpoints =
            if self.sockets.is_empty() { default_endpoints(self.host.root()) } else { self.sockets.clone() };
        let (mut all, mut note, mut answered) = (Vec::new(), None, false);
        for ep in &endpoints {
            let listed = async {
                let engine = Engine::connect(ep, self.deadline).await?;
                Ok::<_, CollectError>((engine.list().await?, engine))
            };
            match listed.await {
                Ok((list, engine)) => {
                    answered = true;
                    all.extend(list.into_iter().map(|c| (c, Source::Engine(engine.clone()))));
                }
                // a default socket that is not there is not a problem; one named in the config is
                Err(CollectError::Unavailable(_)) if self.sockets.is_empty() => {}
                Err(e) => note = Some(e),
            }
        }
        if let Some(root) = self.host.root() {
            match containerd::list(root, &mut self.containerd) {
                Ok(tasks) => {
                    answered |= !tasks.is_empty();
                    all.extend(tasks.into_iter().map(|(c, t)| (c, Source::Containerd(t))));
                }
                // every Docker host also runs a containerd, whose containers the engine already lists
                Err(CollectError::PermissionDenied(_)) if answered => {}
                Err(e) => note = note.or(Some(e)),
            }
        }
        // the same socket mounted at two paths
        let mut seen = HashSet::new();
        all.retain(|(c, _)| seen.insert(c.id.clone()));
        if !answered && note.is_none() {
            note = Some(CollectError::Unavailable("no Docker, Podman or containerd found".into()));
        }
        (all, note)
    }

    fn allows(&self, c: &Container) -> bool {
        self.names.allows(&c.name)
            && self.images.allows(&c.image)
            && (self.labels.is_all()
                || self.labels.allows_any(&c.labels.iter().map(|(k, v)| format!("{k}={v}")).collect::<Vec<_>>()))
    }

    /// `inspect` (when `refresh` or not known yet) and `stats` of the running engine containers.
    async fn read(&mut self, kept: &mut Vec<(Container, Source)>, refresh: bool) -> (Vec<Usage>, Option<CollectError>) {
        let mut usages = vec![Usage::default(); kept.len()];
        let mut note = None;
        let mut gone = HashSet::new();
        for start in (0..kept.len()).step_by(CONCURRENCY) {
            let mut jobs = tokio::task::JoinSet::new();
            for (i, (c, source)) in kept.iter().enumerate().skip(start).take(CONCURRENCY) {
                let Source::Engine(engine) = source else { continue };
                let (engine, id, running) = (engine.clone(), c.id.clone(), c.state == "running");
                let inspect = refresh || !self.inspected.contains_key(&id);
                jobs.spawn(async move {
                    let details = if inspect { Some(engine.inspect(&id).await?) } else { None };
                    let usage = if running { engine.stats(&id).await? } else { None };
                    Ok::<_, CollectError>((i, details, usage))
                });
            }
            while let Some(done) = jobs.join_next().await {
                match done.unwrap_or_else(|e| Err(CollectError::Failed(e.to_string()))) {
                    Ok((i, details, usage)) => {
                        match details {
                            Some(Some(d)) => _ = self.inspected.insert(kept[i].0.id.clone(), d),
                            // removed since the list was read
                            Some(None) => _ = gone.insert(i),
                            None => {}
                        }
                        usages[i] = usage.unwrap_or_default();
                    }
                    Err(e) => note = Some(e),
                }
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
        (usages, note)
    }
}

impl Collector for ContainersCollector {
    fn name(&self) -> &'static str {
        "containers"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        // the collectors run on blocking threads; this small runtime lives for one run
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
        let (mut all, mut note) = rt.block_on(self.list());
        if note.is_none() || !all.is_empty() {
            let names = all.iter().map(|(c, _)| (c.id.clone(), c.name.clone())).collect();
            *self.stats.containers.lock().unwrap_or_else(|p| p.into_inner()) = Some(names);
        }
        all.retain(|(c, _)| self.allows(c));
        // running containers first, then a stable order, so the cap always keeps the same ones
        all.sort_by(|(a, _), (b, _)| {
            (a.state != "running", &a.name, &a.id).cmp(&(b.state != "running", &b.name, &b.id))
        });
        let cut = cap(&mut all, self.max);
        let refresh = due.any(&["container.restarts", "container.healthy", "krm.container.state"]);
        let (usages, failed) = rt.block_on(self.read(&mut all, refresh));
        note = note.or(failed);
        let ids: HashSet<&String> = all.iter().map(|(c, _)| &c.id).collect();
        self.inspected.retain(|id, _| ids.contains(id));
        self.cpu.retain(|id, _| ids.contains(id));

        for ((c, source), mut u) in all.into_iter().zip(usages) {
            let mut c = c;
            match &source {
                Source::Engine(_) => {
                    if let Some(d) = self.inspected.get(&c.id) {
                        (c.restarts, c.cpu_limit, c.mem_limit) = (d.restarts, d.cpu_limit, d.mem_limit);
                        c.uptime_s = u.at_s.zip(d.started_s).map(|(now, at)| (now - at).max(0.0));
                    }
                }
                Source::Containerd(task) => match self.host.root().map(|r| containerd::usage(r, task)) {
                    Some(Ok(v)) => u = v,
                    Some(Err(e)) => note = Some(e),
                    None => {}
                },
            }
            self.emit(due, &c, &u, out);
        }
        if due.has("krm.container.state") {
            self.states.forget_unseen();
        }
        if cut > 0 && note.is_none() {
            note = Some(CollectError::Unavailable(format!(
                "{cut} containers over the limit of {} are not reported: filter with containers, images or labels",
                self.max
            )));
        }
        note.map_or(Ok(()), Err)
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
