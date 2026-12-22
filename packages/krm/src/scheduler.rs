//! The collector scheduler (26 §3, §4.2): one task per collector on a shared Tokio runtime, blocking reads on the
//! blocking pool with a deadline (default 80 % of the interval), ×2 backoff after three misses in a row, per-metric
//! intervals, then the pipeline: label rules, the series cap and local aggregation. Points go to a [`Sink`] (`krm
//! test`, standalone without OTLP) or over a channel to the shipper (`transport`), which batches, sends and buffers.

use std::collections::HashMap;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tokio::sync::mpsc;

use crate::aggregate::Aggregator;
use crate::collect::selfmon::{CollectorStatus, Stats};
use crate::collect::{self, CollectError, Collector, Due, Host, Sample};
use crate::config::Dur;
use crate::config::server::{MAX_INTERVAL, ResolvedCollector, ResolvedMetric, ServerConfig, Stat};
use crate::custom::{self, Conflicts, CustomSample};
use crate::semconv;
use crate::series::{Point, SeriesDef, SeriesGuard};

pub fn now_ms() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// Where points go.
pub trait Sink: Send {
    fn send(&mut self, points: Vec<Point>);
}

/// JSON lines on stdout (`krm run` until a transport is configured, `krm test`).
pub struct StdoutSink;

impl Sink for StdoutSink {
    fn send(&mut self, points: Vec<Point>) {
        use std::io::Write;
        let mut out = std::io::stdout().lock();
        for p in points {
            let _ = serde_json::to_writer(&mut out, &p);
            let _ = out.write_all(b"\n");
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------

/// Run timing of one collector: three missed deadlines in a row double the interval (up to 1 h); three on-time
/// runs halve it back toward the configured one.
#[derive(Debug, Clone)]
pub struct Backoff {
    base: Dur,
    current: Dur,
    misses: u32,
    on_time: u32,
}

impl Backoff {
    pub fn new(base: Dur) -> Self {
        Self { base, current: base, misses: 0, on_time: 0 }
    }

    pub fn interval(&self) -> Dur {
        self.current
    }

    pub fn is_slow(&self) -> bool {
        self.current > self.base || self.misses > 0
    }

    pub fn record(&mut self, missed: bool) {
        if missed {
            self.on_time = 0;
            self.misses += 1;
            if self.misses >= 3 {
                self.current = Dur(self.current.as_ms().saturating_mul(2)).min(MAX_INTERVAL.max(self.base));
                self.misses = 0;
            }
        } else {
            self.misses = 0;
            self.on_time += 1;
            if self.on_time >= 3 && self.current > self.base {
                self.current = Dur(self.current.as_ms() / 2).max(self.base);
                self.on_time = 0;
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------

/// Everything a run adds to the pipeline shares one lock; a panic in one collector must not stop the others.
pub(crate) fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

/// Label rules, per-metric gating, the series cap and aggregation for every collector of a monitor.
pub struct Pipeline {
    common: Vec<(String, String)>,
    drop_labels: Vec<String>,
    rename_labels: Vec<(String, String)>,
    metrics: HashMap<&'static str, ResolvedMetric>,
    last_emit: HashMap<&'static str, i64>,
    guard: SeriesGuard,
    agg: Aggregator,
    stats: Arc<Stats>,
}

impl Pipeline {
    pub fn new(
        monitor: &str,
        host_name: &str,
        cfg: &ServerConfig,
        resolved: &[ResolvedCollector],
        stats: Arc<Stats>,
    ) -> Self {
        let mut common: Vec<(String, String)> = cfg
            .labels
            .iter()
            .filter(|(k, _)| !["monitor", "host.name"].contains(&k.as_str()))
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        common.push(("monitor".into(), monitor.into()));
        common.push(("host.name".into(), host_name.into()));
        Self {
            common,
            drop_labels: cfg.drop_labels.clone(),
            rename_labels: cfg.rename_labels.iter().map(|(k, v)| (k.clone(), v.clone())).collect(),
            metrics: resolved.iter().flat_map(|c| c.metrics.iter().map(|m| (m.name, m.clone()))).collect(),
            last_emit: HashMap::new(),
            guard: SeriesGuard::new(cfg.max_series as usize),
            agg: Aggregator::default(),
            stats,
        }
    }

    /// Metrics of `c` whose interval has elapsed at `now` (a run up to a tenth of the interval early still counts,
    /// so a 30 s metric on a 10 s tick is not pushed to 40 s by jitter).
    pub fn due(&self, c: &ResolvedCollector, now: i64) -> Due {
        Due::from_names(c.metrics.iter().filter(|m| m.enabled).filter_map(|m| {
            let iv = m.interval.as_ms() as i64;
            let ok = self.last_emit.get(m.name).is_none_or(|last| now - last >= iv - iv / 10);
            ok.then_some(m.name)
        }))
    }

    /// Turns a run's samples into points: drops metrics not due, applies label rules and the cap, aggregates.
    pub fn process(&mut self, due: &Due, ts: i64, samples: Vec<Sample>, out: &mut Vec<Point>) {
        for m in self.metrics.keys().copied().filter(|m| due.has(m)).collect::<Vec<_>>() {
            self.last_emit.insert(m, ts);
        }
        let produced = samples.len() as u64;
        for s in samples {
            let Some(m) = self.metrics.get(s.metric) else { continue };
            if !due.has(s.metric) || !m.enabled || !s.value.is_finite() {
                continue;
            }
            let mut labels: Vec<(String, String)> = s
                .labels
                .into_iter()
                .filter(|(k, _)| !self.drop_labels.contains(k) && !m.drop_labels.contains(k))
                .map(|(k, v)| {
                    let k = self.rename_labels.iter().find(|(from, _)| *from == k).map_or(k, |(_, to)| to.clone());
                    (k, v.replace('\0', ""))
                })
                .collect();
            // static and common labels win over a collector label of the same name
            labels.retain(|(k, _)| !self.common.iter().any(|(c, _)| c == k));
            labels.extend(self.common.iter().cloned());
            let def = SeriesDef::new(m.name, m.kind, m.unit, labels);
            let Some(series) = self.guard.admit(def, ts) else { continue };
            match &m.window {
                Some((w, stats)) => self.agg.add(series, ts, s.value, w.as_ms() as i64, stats, out),
                None => out.push(Point::raw(series, ts, s.value)),
            }
        }
        self.stats.points.fetch_add(produced, Ordering::Relaxed);
        self.stats.series_active.store(self.guard.active() as u64, Ordering::Relaxed);
        self.stats.series_dropped.store(self.guard.dropped, Ordering::Relaxed);
    }

    /// Turns the samples of an exec command, a scrape or a check into points. They name their own metric, so there is no
    /// due set: the item's interval decided. A catalog metric (`krm.check.up`) still follows its per-metric settings.
    pub fn process_custom(&mut self, ts: i64, samples: Vec<CustomSample>, conflicts: Conflicts, out: &mut Vec<Point>) {
        let produced = samples.len() as u64;
        for s in samples {
            let m = self.metrics.get(&*s.name);
            if m.is_some_and(|m| !m.enabled) || !s.value.is_finite() {
                continue;
            }
            let mut labels: Vec<(String, String)> = Vec::with_capacity(s.labels.len() + self.common.len());
            for (k, v) in s.labels {
                if self.drop_labels.contains(&k) || m.is_some_and(|m| m.drop_labels.contains(&k)) {
                    continue;
                }
                let k = self.rename_labels.iter().find(|(from, _)| *from == k).map_or(k, |(_, to)| to.clone());
                let taken = self.common.iter().any(|(c, _)| *c == k);
                let ours = ["monitor", "host.name"].contains(&k.as_str());
                let k = match conflicts {
                    _ if !taken => k,
                    Conflicts::Honor if !ours => k,
                    Conflicts::Drop => continue,
                    _ => format!("exported_{k}"),
                };
                labels.push((k, v.replace('\0', "")));
            }
            for (k, v) in &self.common {
                if !labels.iter().any(|(l, _)| l == k) {
                    labels.push((k.clone(), v.clone()));
                }
            }
            let window = m.and_then(|m| m.window.clone());
            let def = SeriesDef::new(&s.name, s.kind, s.unit, labels);
            let Some(series) = self.guard.admit(def, ts) else { continue };
            match window {
                Some((w, stats)) => self.agg.add(series, ts, s.value, w.as_ms() as i64, &stats, out),
                None => out.push(Point::raw(series, ts, s.value)),
            }
        }
        self.stats.points.fetch_add(produced, Ordering::Relaxed);
        self.stats.series_active.store(self.guard.active() as u64, Ordering::Relaxed);
        self.stats.series_dropped.store(self.guard.dropped, Ordering::Relaxed);
    }

    /// Closes aggregation windows that ended (quiet series still report their last window).
    pub fn flush_windows(&mut self, now: i64, out: &mut Vec<Point>) {
        let metrics = &self.metrics;
        let window_of = |s: &SeriesDef| -> Option<(i64, Vec<Stat>)> {
            metrics.get(s.name.as_str()).and_then(|m| m.window.as_ref()).map(|(w, st)| (w.as_ms() as i64, st.clone()))
        };
        self.agg.flush_due(now, &window_of, out);
    }
}

// ---------------------------------------------------------------------------------------------------------------

/// How long a stop waits for the collectors that are running.
const STOP_GRACE: Duration = Duration::from_secs(1);

/// Whether the collector can produce anything on this OS.
fn runs_here(rc: &ResolvedCollector) -> bool {
    semconv::collector(rc.name).is_none_or(|c| c.platforms.contains(&std::env::consts::OS))
}

fn status_of(r: &Result<(), CollectError>, backoff: &Backoff) -> (&'static str, Option<String>) {
    match r {
        Ok(()) if backoff.is_slow() => ("slow", None),
        Ok(()) => ("ok", None),
        Err(CollectError::Unavailable(s)) => ("unavailable", Some(s.clone())),
        Err(CollectError::PermissionDenied(s)) => ("permission_denied", Some(s.clone())),
        Err(CollectError::Failed(s)) => ("error", Some(s.clone())),
    }
}

/// Runs every enabled collector until `shutdown` resolves, sending point batches on `tx`.
pub async fn run(
    cfg: ServerConfig,
    monitor: String,
    host_name: String,
    host: Arc<dyn Host>,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Vec<Point>>,
    shutdown: tokio::sync::watch::Receiver<bool>,
) {
    let resolved = cfg.resolve();
    let pipeline = Arc::new(Mutex::new(Pipeline::new(&monitor, &host_name, &cfg, &resolved, stats.clone())));
    let mut tasks = tokio::task::JoinSet::new();
    custom::spawn(&cfg, &resolved, pipeline.clone(), stats.clone(), tx.clone(), shutdown.clone(), &mut tasks);
    for rc in resolved.into_iter().filter(|c| c.enabled && runs_here(c) && !custom::is_item_collector(c.name)) {
        let collector = Arc::new(Mutex::new(collect::build(&rc, host.clone(), stats.clone())));
        tasks.spawn(collector_loop(rc, collector, pipeline.clone(), stats.clone(), tx.clone(), shutdown.clone()));
    }
    // windows of quiet series close on a 1 s tick
    tasks.spawn({
        let (pipeline, tx, mut shutdown) = (pipeline.clone(), tx.clone(), shutdown.clone());
        async move {
            let mut tick = tokio::time::interval(Duration::from_secs(1));
            loop {
                let stopping = tokio::select! {
                    _ = tick.tick() => false,
                    _ = shutdown.changed() => true,
                };
                let mut out = Vec::new();
                // on stop (shutdown or a new config) open windows close early so their samples are not lost
                let until = if stopping { i64::MAX } else { now_ms() };
                pipeline.lock().unwrap_or_else(|p| p.into_inner()).flush_windows(until, &mut out);
                if stopping {
                    if !out.is_empty() {
                        let _ = tx.try_send(out);
                    }
                    return;
                }
                if !send_or_stop(&tx, out, &mut shutdown).await {
                    return;
                }
            }
        }
    });
    while tasks.join_next().await.is_some() {}
}

async fn collector_loop(
    rc: ResolvedCollector,
    collector: Arc<Mutex<Box<dyn Collector>>>,
    pipeline: Arc<Mutex<Pipeline>>,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Vec<Point>>,
    mut shutdown: tokio::sync::watch::Receiver<bool>,
) {
    let mut backoff = Backoff::new(rc.tick);
    let mut total_misses = 0u64;
    loop {
        let started = tokio::time::Instant::now();
        let now = now_ms();
        let due = pipeline.lock().unwrap_or_else(|p| p.into_inner()).due(&rc, now);
        if !due.is_empty() {
            let c = collector.clone();
            let d = due.clone();
            let job = tokio::task::spawn_blocking(move || {
                // a run still going from an earlier tick (past its deadline) makes this one a miss too
                let Ok(mut c) = c.try_lock() else { return None };
                let mut samples = Vec::new();
                let r = c.collect(&d, &mut samples);
                Some((r, samples))
            });
            let deadline = rc.deadline.duration().min(backoff.interval().duration());
            // a stop lets a running collector finish, but does not wait out one that hangs
            let mut stop = shutdown.clone();
            let run = tokio::select! {
                r = tokio::time::timeout(deadline, job) => r,
                () = async { let _ = stop.changed().await; tokio::time::sleep(STOP_GRACE).await } => return,
            };
            let mut out = Vec::new();
            let (result, missed) = match run {
                Ok(Ok(Some((r, samples)))) => {
                    pipeline.lock().unwrap_or_else(|p| p.into_inner()).process(&due, now, samples, &mut out);
                    (r, false)
                }
                Ok(Ok(None)) | Err(_) => (Ok(()), true),
                Ok(Err(join)) => (Err(CollectError::Failed(format!("collector panicked: {join}"))), false),
            };
            backoff.record(missed);
            total_misses += u64::from(missed);
            let (state, reason) = status_of(&result, &backoff);
            stats.set_status(
                rc.name,
                CollectorStatus {
                    state,
                    reason,
                    last_duration_s: started.elapsed().as_secs_f64(),
                    deadline_misses: total_misses,
                    interval_ms: backoff.interval().as_ms(),
                },
            );
            if !send_or_stop(&tx, out, &mut shutdown).await {
                return;
            }
        }
        tokio::select! {
            _ = tokio::time::sleep_until(started + backoff.interval().duration()) => {}
            _ = shutdown.changed() => return,
        }
    }
}

/// Sends unless empty; false when the receiver is gone or `shutdown` flips while the send waits (a full channel
/// under the `block` buffer policy).
pub(crate) async fn send_or_stop(
    tx: &mpsc::Sender<Vec<Point>>,
    out: Vec<Point>,
    shutdown: &mut tokio::sync::watch::Receiver<bool>,
) -> bool {
    if out.is_empty() {
        return true;
    }
    tokio::select! {
        r = tx.send(out) => r.is_ok(),
        _ = shutdown.changed() => false,
    }
}

/// A collector's name and the result of its run.
pub type RunResult = (&'static str, Result<(), CollectError>);

/// Runs the enabled collectors twice, `gap` apart, and returns the points of the second run (rates and CPU shares
/// need two readings) plus each collector's result (`krm test`). Sends nothing.
pub fn run_once(
    cfg: &ServerConfig,
    only: Option<&str>,
    host: Arc<dyn Host>,
    gap: Duration,
) -> (Vec<Point>, Vec<RunResult>) {
    let stats = Arc::new(Stats::default());
    let resolved: Vec<ResolvedCollector> =
        cfg.resolve().into_iter().filter(|c| only.map_or(c.enabled && runs_here(c), |o| o == c.name)).collect();
    let mut pipeline = Pipeline::new("test", "test", cfg, &resolved, stats.clone());
    let items: Vec<&'static str> = resolved.iter().map(|c| c.name).filter(|n| custom::is_item_collector(n)).collect();
    let mut collectors: Vec<(ResolvedCollector, Box<dyn Collector>)> = resolved
        .into_iter()
        .filter(|c| !custom::is_item_collector(c.name))
        .map(|rc| {
            let c = collect::build(&rc, host.clone(), stats.clone());
            (rc, c)
        })
        .collect();
    for (rc, c) in &mut collectors {
        let _ = c.collect(&Due::all_of(rc).now(), &mut Vec::new());
    }
    std::thread::sleep(gap);
    let mut points = Vec::new();
    let mut results = Vec::new();
    let ts = now_ms();
    for (rc, c) in &mut collectors {
        let due = Due::all_of(rc).now();
        let mut samples = Vec::new();
        let r = c.collect(&due, &mut samples);
        // `krm test` shows raw values even for aggregated metrics
        for s in samples {
            if let Some(m) = pipeline.metrics.get_mut(s.metric) {
                m.window = None;
            }
            pipeline.process(&due, ts, vec![s], &mut points);
        }
        results.push((rc.name, r));
    }
    for m in pipeline.metrics.values_mut() {
        m.window = None;
    }
    for name in items {
        results.push((name, custom::run_once(cfg, name, &mut pipeline, &mut points)));
    }
    (points, results)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::collect::host::{CpuStat, MemStat, RecordedHost, Snapshot};

    #[test]
    fn backoff_doubles_after_three_misses_and_recovers() {
        let mut b = Backoff::new(Dur::secs(10));
        b.record(true);
        b.record(true);
        assert_eq!(b.interval(), Dur::secs(10));
        assert!(b.is_slow());
        b.record(true);
        assert_eq!(b.interval(), Dur::secs(20));
        for _ in 0..3 {
            b.record(true);
        }
        assert_eq!(b.interval(), Dur::secs(40));
        for _ in 0..3 {
            b.record(false);
        }
        assert_eq!(b.interval(), Dur::secs(20));
        for _ in 0..3 {
            b.record(false);
        }
        assert_eq!(b.interval(), Dur::secs(10));
        assert!(!b.is_slow());
        let mut capped = Backoff::new(Dur::mins(45));
        for _ in 0..6 {
            capped.record(true);
        }
        assert_eq!(capped.interval(), MAX_INTERVAL, "never past 1h");
    }

    fn cfg(json: serde_json::Value) -> ServerConfig {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn per_metric_gating() {
        let c = ServerConfig::default();
        let r = c.resolve();
        let disk = r.iter().find(|c| c.name == "disk").unwrap();
        let mut p = Pipeline::new("m", "h", &c, &r, Arc::new(Stats::default()));
        let d0 = p.due(disk, 0);
        assert!(d0.has("system.filesystem.usage") && d0.has("system.disk.io"));
        p.process(&d0, 0, vec![], &mut Vec::new());
        let d1 = p.due(disk, 10_000);
        assert!(d1.has("system.disk.io"));
        assert!(!d1.has("system.filesystem.usage"));
        p.process(&d1, 10_000, vec![], &mut Vec::new());
        let d3 = p.due(disk, 29_500);
        assert!(d3.has("system.filesystem.usage"), "a run slightly early still counts");
    }

    #[test]
    fn labels_cap_and_aggregation() {
        let c = cfg(serde_json::json!({
            "labels": {"dc": "fra1", "monitor": "ignored-by-validation"},
            "drop_labels": ["state"],
            "rename_labels": {"interface": "nic"},
            "max_series": 3,
            "collectors": {"network": {"metrics": {"system.network.io":
                {"aggregate": "window", "window": "10s", "stats": ["max", "count"]}}}}
        }));
        let r = c.resolve();
        let stats = Arc::new(Stats::default());
        let mut p = Pipeline::new("web-1", "host-a", &c, &r, stats.clone());
        let due = Due::from_names(["system.memory.usage", "system.network.io"]);
        let mut out = Vec::new();
        p.process(
            &due,
            1_000,
            vec![
                Sample::new("system.memory.usage", 1.0).label("state", "used").label("monitor", "evil"),
                Sample::new("system.network.io", 5.0).label("interface", "eth0").label("direction", "receive"),
                Sample::new("system.network.io", f64::NAN).label("interface", "eth0").label("direction", "transmit"),
                Sample::new("system.cpu.utilization", 1.0).label("state", "idle"),
            ],
            &mut out,
        );
        assert_eq!(out.len(), 1, "network.io is windowed, NaN dropped, cpu not due");
        let l = &out[0].series.labels;
        assert!(l.contains(&("monitor".into(), "web-1".into())), "{l:?}");
        assert!(l.contains(&("host.name".into(), "host-a".into())));
        assert!(l.contains(&("dc".into(), "fra1".into())));
        assert_eq!(l.iter().filter(|(k, _)| k == "monitor").count(), 1);
        assert!(!l.iter().any(|(k, _)| k == "state"));

        p.process(
            &due,
            5_000,
            vec![Sample::new("system.network.io", 9.0).label("interface", "eth0").label("direction", "receive")],
            &mut out,
        );
        p.flush_windows(20_000, &mut out);
        let agg = out.iter().find(|p| p.series.name == "system.network.io").unwrap();
        assert!(agg.series.labels.contains(&("nic".into(), "eth0".into())));
        assert_eq!((agg.value, agg.max, agg.count), (9.0, None, Some(2)), "counters keep last");

        // cap: two series known, a third and fourth are dropped
        p.process(
            &due,
            30_000,
            vec![
                Sample::new("system.network.io", 1.0).label("interface", "eth1").label("direction", "receive"),
                Sample::new("system.network.io", 1.0).label("interface", "eth2").label("direction", "receive"),
                Sample::new("system.network.io", 1.0).label("interface", "eth3").label("direction", "receive"),
            ],
            &mut out,
        );
        assert_eq!(stats.series_active.load(Ordering::Relaxed), 3);
        assert_eq!(stats.series_dropped.load(Ordering::Relaxed), 2);
    }

    #[test]
    fn run_once_on_recorded_host() {
        let snap = |busy: f64| Snapshot {
            cpu: Some(CpuStat {
                usage: Some(busy),
                core_usage: vec![busy],
                logical_count: Some(1),
                ..Default::default()
            }),
            memory: Some(MemStat { total: 100, free: 40, available: Some(50), ..Default::default() }),
            ..Default::default()
        };
        let host = Arc::new(RecordedHost::new(vec![snap(0.1), snap(0.25)]));
        let c = ServerConfig::default();
        let (points, results) = run_once(&c, Some("memory"), host.clone(), Duration::ZERO);
        assert_eq!(results, vec![("memory", Ok(()))]);
        let util = points.iter().find(|p| p.series.name == "system.memory.utilization").unwrap();
        assert_eq!(util.value, 0.5);
        let (_, results) = run_once(&c, Some("temperature"), host, Duration::ZERO);
        assert!(matches!(results[0].1, Err(CollectError::Unavailable(_))));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn scheduler_runs_collectors_and_stops() {
        let host = Arc::new(RecordedHost::new(vec![Snapshot {
            memory: Some(MemStat { total: 100, free: 40, ..Default::default() }),
            ..Default::default()
        }]));
        let c = cfg(serde_json::json!({"collectors": {
            "cpu": {"enabled": false}, "disk": {"enabled": false}, "network": {"enabled": false},
            "uptime": {"enabled": false}, "temperature": {"enabled": false}, "fds": {"enabled": false},
            "self": {"enabled": false}
        }}));
        let (tx, mut rx) = mpsc::channel(16);
        let (stop, shutdown) = tokio::sync::watch::channel(false);
        let stats = Arc::new(Stats::default());
        let task = tokio::spawn(run(c, "m".into(), "h".into(), host, stats.clone(), tx, shutdown));
        let first = rx.recv().await.unwrap();
        assert!(first.iter().any(|p| p.series.name == "system.memory.usage"));
        assert_eq!(stats.statuses()["memory"].state, "ok");
        stop.send(true).unwrap();
        task.await.unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_stop_does_not_wait_for_a_collector_that_hangs() {
        struct Hangs(std::sync::mpsc::Receiver<()>, mpsc::Sender<Vec<Point>>);
        impl Collector for Hangs {
            fn name(&self) -> &'static str {
                "systemd"
            }
            fn collect(&mut self, _: &Due, _: &mut Vec<Sample>) -> Result<(), CollectError> {
                let _ = self.1.try_send(Vec::new()); // it runs
                let _ = self.0.recv();
                Ok(())
            }
        }
        let c = ServerConfig::default();
        let resolved = c.resolve();
        let rc = resolved.iter().find(|c| c.name == "systemd").unwrap().clone();
        let stats = Arc::new(Stats::default());
        let pipeline = Arc::new(Mutex::new(Pipeline::new("m", "h", &c, &resolved, stats.clone())));
        let (release, gate) = std::sync::mpsc::channel();
        let (tx, mut rx) = mpsc::channel(4);
        let (stop, shutdown) = tokio::sync::watch::channel(false);
        let hangs: Box<dyn Collector> = Box::new(Hangs(gate, tx.clone()));
        let task = tokio::spawn(collector_loop(rc, Arc::new(Mutex::new(hangs)), pipeline, stats, tx, shutdown));
        rx.recv().await.unwrap();
        stop.send(true).unwrap();
        // its deadline is 48 s
        tokio::time::timeout(Duration::from_secs(30), task).await.expect("stopped").unwrap();
        drop(release);
    }
}
