//! Language runtimes (26 §6, #548): detection, and the `runtimes[]` targets read by the methods of §6.2.
//!
//! Detection lists the runtimes on the machine and touches none of them. A target reads one: the OS gives its process
//! basics whatever the method, and the first method that answers gives the runtime's own metrics (`auto` tries them in
//! the order of [`crate::config::runtimes::Runtime::methods`]).
//!
//! What §6.2 left to verify, and what was found:
//!
//! | Question | Answer |
//! |---|---|
//! | `hsperfdata` v2 layout and counter names on JDK 21 and 25 | As in [`jvm`]; the same on 17, 21 and 25. ZGC numbers its collectors 0 and 2, and `sun.rt.safepointTime` is in nanoseconds since JDK 17, not in ticks. |
//! | Node.js inspector, `Runtime.getHeapUsage` and event loop delay | Works read-only for heap, spaces, resources and event loop *utilization*. A delay needs a histogram living in the process, so it is behind `event_loop_delay` ([`node`]). |
//! | Name of the OTel package | `@opentelemetry/instrumentation-runtime-node`. |
//! | py-spy output | 0.4: `dump --json` prints an array of threads with `active` and `owns_gil` ([`spy`]). |
//! | .NET IPC, nettrace and counter payloads on 8 and 10 | The same on both: `CollectTracing2`, nettrace version 4 with compressed headers, `Mean` or `Increment` payloads ([`dotnet`], [`nettrace`]). `dotnet-counters` prints other names from .NET 9 on; both are read. |
//! | rbspy `snapshot` for a thread count | It cannot: it prints one stack. Threads come from the OS, rbspy only says whether Ruby code was running ([`spy`]). |
//! | OTel Ruby runtime metrics | None are stable; the `ket-otel` gem has its own reporter. |
//! | PHP-FPM status over HTTP and FastCGI | `?json` over both ([`php`]); `full` is not asked for, it lists request URLs. |

pub mod beam;
pub mod detect;
pub mod dotnet;
pub mod exporters;
pub mod go;
pub mod http;
pub mod jvm;
pub mod nettrace;
pub mod node;
pub mod php;
pub mod procs;
pub mod prom;
pub mod spy;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use serde_json::Value;
use tokio::task::{Id, JoinError, JoinSet};

use crate::collect::selfmon::Stats;
use crate::collect::{CollectError, Collector, Due, Sample};
use crate::config::runtimes::{Method, Runtime, RuntimeTarget};
use crate::config::server::ResolvedCollector;
use procs::{Detail, Matcher, Proc, ProcSource};

const DEFAULT_TIMEOUT: Duration = Duration::from_secs(5);

/// The metrics one method read from one process or endpoint.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Reading {
    pub samples: Vec<Sample>,
}

impl Reading {
    pub fn push(&mut self, metric: &'static str, labels: &[(&str, &str)], value: f64) {
        let s = labels.iter().fold(Sample::new(metric, value), |s, (k, v)| s.label(k, *v));
        self.samples.push(s);
    }

    pub fn opt(&mut self, metric: &'static str, labels: &[(&str, &str)], value: Option<f64>) {
        if let Some(v) = value {
            self.push(metric, labels, v);
        }
    }

    pub fn has(&self, metric: &str) -> bool {
        self.samples.iter().any(|s| s.metric == metric)
    }

    /// An answer without a single known metric is the wrong endpoint, not an empty one.
    fn non_empty(self, why: &str) -> Result<Self, CollectError> {
        if self.samples.is_empty() { Err(CollectError::Failed(why.into())) } else { Ok(self) }
    }
}

/// A process of a target, with what the OS says about it.
#[derive(Debug, Clone)]
struct Instance {
    proc: Proc,
    detail: Detail,
    /// Its other processes (the workers of a PHP-FPM pool), counted into it.
    children: Vec<(Proc, Detail)>,
}

/// State kept per process between reads.
#[derive(Default)]
struct Attached {
    eventpipe: Option<dotnet::Session>,
    sampler: spy::Background,
    counters: spy::Background,
    event_loop: node::Loop,
    signalled: bool,
}

struct Target {
    cfg: Arc<RuntimeTarget>,
    root: PathBuf,
    interval: Duration,
    timeout: Duration,
    matcher: Option<Matcher>,
    client: Option<Result<http::Client, CollectError>>,
    last: Option<Instant>,
    /// CPU seconds and when they were read, by pid and start.
    cpu: HashMap<(u32, u64), (f64, Instant)>,
    attached: HashMap<(u32, u64), Attached>,
    event_loop: node::Loop,
    beam: beam::Node,
}

type Outcome = Result<Reading, CollectError>;
/// Readings by the process they belong to.
type Readings = Vec<(Option<u32>, Reading)>;

impl Target {
    fn new(cfg: Arc<RuntimeTarget>, root: &Path, default_interval: Duration) -> Self {
        let timeout = cfg.timeout.map_or(DEFAULT_TIMEOUT, |d| d.duration());
        let web = |e: &&String| e.starts_with("http://") || e.starts_with("https://");
        let client = cfg.endpoint.as_ref().filter(web).map(|e| http::Client::new(&cfg, e, timeout));
        Self {
            matcher: cfg.r#match.as_ref().map(|m| Matcher::new(m, root)),
            root: root.into(),
            interval: cfg.interval.map_or(default_interval, |d| d.duration()),
            timeout,
            client,
            last: None,
            cpu: HashMap::new(),
            attached: HashMap::new(),
            event_loop: None,
            beam: beam::Node::default(),
            cfg,
        }
    }

    /// Whether the interval has passed (a tick a little early still counts, as in the scheduler).
    fn due(&self, now: Instant) -> bool {
        self.last.is_none_or(|t| now.duration_since(t) >= self.interval - self.interval / 10)
    }

    fn wants_processes(&self) -> bool {
        self.matcher.is_some() || self.cfg.pid.is_some()
    }

    fn find(&self, all: &[Proc], src: &mut dyn ProcSource) -> Result<Vec<Instance>, CollectError> {
        let mut found: Vec<Proc> = match (&self.matcher, self.cfg.pid) {
            (Some(m), _) => m.find(all, src)?.into_iter().cloned().collect(),
            (None, Some(pid)) => all.iter().filter(|p| p.pid == pid).cloned().collect(),
            (None, None) => return Ok(Vec::new()),
        };
        let mut children: Vec<Proc> = Vec::new();
        if self.cfg.runtime == Runtime::Php {
            // a pool is its master: workers come and go
            let pids: HashSet<u32> = found.iter().map(|p| p.pid).collect();
            (children, found) = found.into_iter().partition(|p| p.parent.is_some_and(|pp| pids.contains(&pp)));
        }
        found.truncate(self.cfg.options.max_processes as usize);
        let pids: Vec<u32> = found.iter().chain(&children).map(|p| p.pid).collect();
        let mut details = src.details(&pids);
        let mut detail = |p: &Proc| details.remove(&p.pid).unwrap_or_default();
        let children: Vec<(Proc, Detail)> = children.into_iter().map(|p| (p.clone(), detail(&p))).collect();
        Ok(found
            .into_iter()
            .map(|p| Instance {
                detail: detail(&p),
                children: children.iter().filter(|(c, _)| c.parent == Some(p.pid)).cloned().collect(),
                proc: p,
            })
            .collect())
    }

    /// The process basics every target has (26 §6.1).
    fn basics(&mut self, instances: &[Instance]) -> Readings {
        let now = Instant::now();
        let mut seen = HashMap::new();
        let mut out = Vec::new();
        for i in instances {
            let all: Vec<(&Proc, &Detail)> =
                std::iter::once((&i.proc, &i.detail)).chain(i.children.iter().map(|(p, d)| (p, d))).collect();
            let (mut used, mut primed) = (0.0, false);
            for (p, _) in &all {
                let key = (p.pid, p.start);
                if let Some((cpu, at)) = self.cpu.get(&key) {
                    primed = true;
                    let secs = now.duration_since(*at).as_secs_f64();
                    if secs > 0.0 {
                        used += (p.cpu_s - cpu).max(0.0) / secs;
                    }
                }
                seen.insert(key, (p.cpu_s, now));
            }
            // a part of the processes would look like fewer threads or files
            let sum = |f: fn(&Detail) -> Option<u64>| all.iter().map(|(_, d)| f(d)).sum::<Option<u64>>();
            let mut r = Reading::default();
            r.opt("krm.runtime.cpu.utilization", &[], primed.then(|| (used / procs::cpus()).min(1.0)));
            r.push("krm.runtime.memory.usage", &[], all.iter().map(|(p, _)| p.rss as f64).sum());
            r.opt("krm.runtime.thread.count", &[], sum(|d| d.threads).map(|n| n as f64));
            r.opt("krm.runtime.open_file_descriptor.count", &[], sum(|d| d.fds).map(|n| n as f64));
            r.push("krm.runtime.uptime", &[], i.proc.uptime_s);
            r.push("krm.runtime.process.count", &[], all.len() as f64);
            out.push((Some(i.proc.pid), r));
        }
        self.cpu = seen;
        out
    }

    /// Reads the target once: process basics, then its methods. `Err` is the reason a method did not answer; the
    /// samples stand either way.
    async fn read(&mut self, instances: Vec<Instance>) -> (Vec<Sample>, Result<(), CollectError>) {
        let mut out = self.basics(&instances);
        self.attached.retain(|k, _| instances.iter().any(|i| (i.proc.pid, i.proc.start) == *k));
        let running = !self.wants_processes() || !instances.is_empty();
        let mut result = if running {
            let timeout = self.timeout;
            let mut got = Vec::new();
            let r = tokio::time::timeout(timeout, self.methods(&instances, &mut got)).await.unwrap_or_else(|_| {
                Err(CollectError::Failed(format!("no answer within {timeout:?}: raise the target's timeout")))
            });
            out.append(&mut got);
            r
        } else {
            Err(CollectError::Unavailable("no process matches: check match, or that it runs".into()))
        };
        // the OS fills what the runtime's own answer left out
        for i in &instances {
            let pid = Some(i.proc.pid);
            let get = |m: &str| {
                let own = out.iter().filter(|(p, _)| *p == pid).flat_map(|(_, r)| &r.samples);
                own.into_iter().find(|s| s.metric == m).map(|s| s.value)
            };
            let has = |m: &str| out.iter().any(|(p, r)| (p.is_none() || *p == pid) && r.has(m));
            let mut r = Reading::default();
            for (runtime, metric, from) in [
                (Runtime::Java, "jvm.cpu.recent_utilization", "krm.runtime.cpu.utilization"),
                (Runtime::Python, "cpython.thread.count", "krm.runtime.thread.count"),
                (Runtime::Ruby, "ruby.thread.count", "krm.runtime.thread.count"),
            ] {
                if self.cfg.runtime == runtime && !has(metric) {
                    r.opt(metric, &[], get(from));
                }
            }
            out.push((pid, r));
        }
        // with `auto`, a running process counts as read even when only the OS knows about it
        let up = running && (result.is_ok() || (self.cfg.method == Method::Auto && !instances.is_empty()));
        let mut own = Reading::default();
        own.push("krm.runtime.up", &[], f64::from(u8::from(up)));
        out.push((None, own));
        if let Err(e) = &mut result {
            let (CollectError::Unavailable(s) | CollectError::PermissionDenied(s) | CollectError::Failed(s)) = e;
            *s = format!("runtime {:?}: {s}", self.cfg.name);
        }
        (self.label(out, &instances), result)
    }

    fn label(&self, readings: Readings, instances: &[Instance]) -> Vec<Sample> {
        let service = |i: Option<&Instance>| {
            self.cfg.service_name.clone().or_else(|| i?.detail.service_name.clone()).filter(|s| !s.is_empty())
        };
        let mut out = Vec::new();
        for (pid, r) in readings {
            // what an endpoint says belongs to the target's process when it has only one
            let i = match pid {
                Some(pid) => instances.iter().find(|i| i.proc.pid == pid),
                None => instances.first().filter(|_| instances.len() == 1),
            };
            for s in r.samples {
                let up = s.metric == "krm.runtime.up";
                let mut s = s.label("runtime", self.cfg.runtime.as_str()).label("target", &self.cfg.name);
                if let Some(i) = i.filter(|_| !up) {
                    s = s.label("process.pid", i.proc.pid.to_string());
                }
                if let Some(name) = service(i) {
                    s = s.label("service.name", name);
                }
                out.push(s);
            }
        }
        out
    }

    async fn methods(&mut self, instances: &[Instance], out: &mut Readings) -> Result<(), CollectError> {
        let auto = self.cfg.method == Method::Auto;
        let methods: Vec<Method> = match self.cfg.method {
            Method::Auto => self.cfg.runtime.methods().to_vec(),
            Method::Process => return Ok(()),
            m => vec![m],
        };
        let mut answered = false;
        let mut error = None;
        for m in methods {
            // these add what the first method cannot know; the others are alternatives
            let adds = matches!(m, Method::Pprof | Method::PySpy | Method::Rbspy);
            if auto && answered && !adds {
                continue;
            }
            match self.method(m, instances, auto, out).await {
                None => {}
                Some(Ok(())) => answered = true,
                // an application without pprof is not a broken one
                Some(Err(_)) if m == Method::Pprof && answered => {}
                Some(Err(e)) if error.is_none() => error = Some((e, adds)),
                Some(Err(_)) => {}
            }
        }
        match error {
            // an alternative that failed before another one worked is not a problem
            Some((e, adds)) if adds || !answered => Err(e),
            _ => Ok(()),
        }
    }

    /// Runs one method; `None` when the target is not set up for it.
    async fn method(
        &mut self,
        m: Method,
        instances: &[Instance],
        auto: bool,
        out: &mut Readings,
    ) -> Option<Result<(), CollectError>> {
        let cfg = self.cfg.clone();
        let o = &cfg.options;
        if m.needs_endpoint() || (m == Method::Inspector && cfg.endpoint.is_some()) || m == Method::Distribution {
            let r = match m {
                Method::Distribution => {
                    if o.node.is_none() || o.cookie.is_none() {
                        return None;
                    }
                    self.beam.read(o).await
                }
                Method::FpmStatus => {
                    cfg.endpoint.as_ref()?;
                    match &self.client {
                        Some(Err(e)) => Err(e.clone()),
                        Some(Ok(c)) => php::status(&cfg, Some(c)).await,
                        None => php::status(&cfg, None).await,
                    }
                }
                Method::Inspector => {
                    let url = cfg.endpoint.as_deref().and_then(|e| reqwest::Url::parse(e).ok())?;
                    let addr = format!("{}:{}", url.host_str()?, url.port().unwrap_or(9229));
                    node::inspector(&addr, None, o.event_loop_delay, &mut self.event_loop).await
                }
                _ => match self.client.as_ref()? {
                    Err(e) => Err(e.clone()),
                    Ok(c) => match m {
                        Method::Jolokia => jvm::jolokia(c).await,
                        Method::Expvar => go::expvar(c).await,
                        Method::Pprof => go::pprof(c).await,
                        _ => exporters::read(c, cfg.runtime).await,
                    },
                },
            };
            return Some(r.map(|r| out.push((None, r))));
        }
        let mut worked = None;
        let mut error = None;
        for i in instances {
            let st = self.attached.entry((i.proc.pid, i.proc.start)).or_default();
            match st.read(m, i, &cfg, &self.root, auto).await {
                None => {}
                Some(Ok(r)) => {
                    worked = Some(Ok(()));
                    out.push((Some(i.proc.pid), r));
                }
                Some(Err(e)) => error = error.or(Some(Err(e))),
            }
        }
        // one process of several may be starting or stopping
        worked.or(error)
    }
}

impl Attached {
    /// One per-process method on one process.
    async fn read(&mut self, m: Method, i: &Instance, cfg: &RuntimeTarget, root: &Path, auto: bool) -> Option<Outcome> {
        let (pid, o, tmp) = (i.proc.pid, &cfg.options, i.detail.tmpdir.as_deref());
        let limit = o.command_timeout.duration();
        // a sample still being taken is not an error
        let background = |r: Result<Option<Reading>, CollectError>| Some(r.map(Option::unwrap_or_default));
        match m {
            Method::Hsperfdata => Some(jvm::hsperfdata(root, pid, tmp)),
            Method::Inspector => {
                let configured = detect::inspect_address(&i.proc.cmdline);
                if auto && configured.is_none() && !o.allow_inspector_signal {
                    return None;
                }
                let addr = configured.clone().unwrap_or_else(|| "127.0.0.1:9229".into());
                if configured.is_none() && o.allow_inspector_signal && !self.signalled {
                    // SIGUSR1 ends programs that do not expect it
                    if detect::by_name(i.proc.program()) != Some(Runtime::Node) {
                        return Some(Err(CollectError::Failed(format!(
                            "process {pid} is {:?}, not node: no signal was sent; narrow the match",
                            i.proc.program()
                        ))));
                    }
                    if let Err(e) = node::open_inspector(pid) {
                        return Some(Err(e));
                    }
                    self.signalled = true;
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
                let expect = Some(procs::inner_pid(pid));
                Some(node::inspector(&addr, expect, o.event_loop_delay, &mut self.event_loop).await)
            }
            Method::Eventpipe => {
                let r = match &mut self.eventpipe {
                    Some(s) => s.read().await,
                    None => match dotnet::Session::open(root, pid, tmp).await {
                        Ok(s) => self.eventpipe.insert(s).read().await,
                        Err(e) => Err(e),
                    },
                };
                if r.is_err() {
                    self.eventpipe = None;
                }
                Some(r)
            }
            Method::DotnetCounters => {
                let path = o.dotnet_counters_path.clone()?;
                let every = o.sampler_interval.duration();
                background(self.counters.poll(every, || dotnet::dotnet_counters(path, pid, limit)).await)
            }
            Method::PySpy => {
                let path = o.py_spy_path.clone()?;
                background(self.sampler.poll(o.sampler_interval.duration(), || spy::py_spy(path, pid, limit)).await)
            }
            Method::Rbspy => {
                let path = o.rbspy_path.clone()?;
                background(self.sampler.poll(o.sampler_interval.duration(), || spy::rbspy(path, pid, limit)).await)
            }
            _ => None,
        }
    }
}

/// A target after its read.
type Done = (Target, Vec<Sample>, Result<(), CollectError>);

pub struct RuntimesCollector {
    /// Its own runtime: sessions and connections live between runs, and `collect` is called on a blocking thread.
    rt: Option<tokio::runtime::Runtime>,
    /// The targets no read is running for.
    targets: Vec<Target>,
    configs: Vec<Arc<RuntimeTarget>>,
    /// Running reads. One may outlast a run of the collector: its samples go out with a later one.
    jobs: JoinSet<Done>,
    running: HashMap<Id, Arc<RuntimeTarget>>,
    /// The newest samples of each target that did not go out yet.
    held: BTreeMap<String, Vec<Sample>>,
    default_interval: Duration,
    deadline: Duration,
    root: PathBuf,
    source: Box<dyn ProcSource>,
    detector: detect::Detector,
    detect_every: Option<Duration>,
    detected: Option<Instant>,
    /// The last problem of each target, so one read less often does not flicker.
    problems: HashMap<String, CollectError>,
    stats: Arc<Stats>,
}

impl RuntimesCollector {
    pub fn new(rc: &ResolvedCollector, root: &Path, stats: Arc<Stats>) -> Self {
        Self::with_source(rc, root, stats, Box::new(procs::SystemProcs::default()))
    }

    pub fn with_source(rc: &ResolvedCollector, root: &Path, stats: Arc<Stats>, source: Box<dyn ProcSource>) -> Self {
        let configs: Vec<Arc<RuntimeTarget>> = rc.runtimes.targets.iter().cloned().map(Arc::new).collect();
        let (default_interval, deadline) = (rc.runtimes.interval.duration(), rc.deadline.duration());
        Self {
            rt: tokio::runtime::Builder::new_multi_thread().worker_threads(1).enable_all().build().ok(),
            targets: configs.iter().map(|c| Target::new(c.clone(), root, default_interval)).collect(),
            configs,
            jobs: JoinSet::new(),
            running: HashMap::new(),
            held: BTreeMap::new(),
            default_interval,
            deadline,
            root: root.into(),
            source,
            detector: detect::Detector::default(),
            detect_every: rc.runtimes.detect.map(|d| d.duration()),
            detected: None,
            problems: HashMap::new(),
            stats,
        }
    }

    /// Takes a finished read back.
    fn finish(&mut self, done: Result<(Id, Done), JoinError>) -> Id {
        let id = match &done {
            Ok((id, _)) => *id,
            Err(e) => e.id(),
        };
        let cfg = self.running.remove(&id);
        match (done, cfg) {
            (Ok((_, (t, samples, r))), _) => {
                self.held.insert(t.cfg.name.clone(), samples);
                match r {
                    Ok(()) => self.problems.remove(&t.cfg.name),
                    Err(e) => self.problems.insert(t.cfg.name.clone(), e),
                };
                self.targets.push(t);
            }
            // a target whose read panicked starts over
            (Err(_), Some(cfg)) => self.targets.push(Target::new(cfg, &self.root, self.default_interval)),
            (Err(_), None) => {}
        }
        id
    }
}

impl Drop for RuntimesCollector {
    fn drop(&mut self) {
        // the collector may be dropped inside another runtime, where waiting is not allowed
        if let Some(rt) = self.rt.take() {
            rt.shutdown_background();
        }
    }
}

impl Collector for RuntimesCollector {
    fn name(&self) -> &'static str {
        "runtimes"
    }

    fn collect(&mut self, due: &Due, out: &mut Vec<Sample>) -> Result<(), CollectError> {
        let now = Instant::now();
        while let Some(done) = self.jobs.try_join_next_with_id() {
            self.finish(done);
        }
        let detect = self
            .detect_every
            .is_some_and(|every| self.detected.is_none_or(|t| now.duration_since(t) >= every - every / 10));
        let ready = |t: &Target| due.is_now() || t.due(now);
        let list = detect || self.targets.iter().any(|t| ready(t) && t.wants_processes());
        let procs = if list { self.source.list()? } else { Vec::new() };
        if detect {
            self.detected = Some(now);
            let found = self.detector.detect(&procs, &self.root);
            self.stats.set_runtimes(found);
        }
        let Some(rt) = self.rt.as_ref().map(|rt| rt.handle().clone()) else {
            return Err(CollectError::Failed("cannot start the runtime reader".into()));
        };
        let (go, stay): (Vec<Target>, Vec<Target>) = std::mem::take(&mut self.targets).into_iter().partition(ready);
        self.targets = stay;
        let mut started = HashSet::new();
        for mut t in go {
            let cfg = t.cfg.clone();
            let found = t.find(&procs, self.source.as_mut());
            t.last = Some(now);
            let job = self.jobs.spawn_on(
                async move {
                    let (samples, r) = match found {
                        Ok(instances) => t.read(instances).await,
                        Err(e) => (Vec::new(), Err(e)),
                    };
                    (t, samples, r)
                },
                &rt,
            );
            started.insert(job.id());
            self.running.insert(job.id(), cfg);
        }
        // Waits for this run's reads as long as the collector's deadline allows, leaving room to hand the samples over.
        // A read that is still going then holds up neither the other targets nor the next run.
        let until = (!due.is_now()).then(|| tokio::time::Instant::from_std(now + self.deadline * 9 / 10));
        while !started.is_empty() {
            let next = self.jobs.join_next_with_id();
            let done = rt.block_on(async {
                match until {
                    Some(until) => tokio::time::timeout_at(until, next).await.ok().flatten(),
                    None => next.await,
                }
            });
            let Some(done) = done else { break };
            let id = self.finish(done);
            started.remove(&id);
        }
        for samples in self.held.values_mut() {
            out.extend(samples.extract_if(.., |s| due.has(s.metric)));
        }
        // in the order of the config, so the status names the same target every time
        self.configs.iter().find_map(|c| self.problems.get(&c.name)).map_or(Ok(()), |e| Err(e.clone()))
    }
}

/// The list the hello and the status send (26 §6.1).
pub fn inventory(stats: &Stats) -> Vec<Value> {
    stats.runtimes.lock().unwrap_or_else(|p| p.into_inner()).clone()
}
