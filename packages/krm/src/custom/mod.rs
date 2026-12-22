//! Custom collection (26 §7.1–§7.3): exec commands, scrape targets and checks. Each configured item is its own task with
//! its own interval and timeout; its samples share the pipeline (label rules, series cap, aggregation) with the
//! built-in collectors.

pub mod checks;
pub mod exec;
pub mod jsonpath;
pub mod nagios;
pub mod ping;
pub mod promtext;
pub mod scrape;
pub mod tls;

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::sync::{mpsc, watch};
use tokio::task::JoinSet;

use crate::collect::CollectError;
use crate::collect::selfmon::{CheckState, CollectorStatus, Stats};
use crate::config::Dur;
use crate::config::custom::{Check, ExecCommand, ScrapeTarget};
use crate::config::server::{ResolvedCollector, ServerConfig};
use crate::scheduler::{Pipeline, lock, now_ms, send_or_stop};
use crate::semconv::{self, Kind};
use crate::series::Point;

/// One value of a metric the config (or the scraped endpoint) names.
#[derive(Debug, Clone, PartialEq)]
pub struct CustomSample {
    pub name: Cow<'static, str>,
    pub kind: Kind,
    pub unit: Cow<'static, str>,
    pub labels: Vec<(String, String)>,
    pub value: f64,
}

impl CustomSample {
    /// A sample of a catalog metric.
    pub fn of(name: &'static str, value: f64) -> Self {
        let m = semconv::metric(name).expect("a catalog metric");
        Self { name: name.into(), kind: m.kind, unit: m.unit.into(), labels: Vec::new(), value }
    }

    pub fn label(mut self, k: &str, v: impl Into<String>) -> Self {
        self.labels.push((k.to_string(), v.into()));
        self
    }
}

/// What happens to a sample's label that KRM also sets (a static label, `monitor`, `host.name`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Conflicts {
    Drop,
    /// Kept as `exported_<label>` (`honor_labels: false`).
    Export,
    /// The sample's label wins, except for `monitor` and `host.name` (`honor_labels: true`).
    Honor,
}

/// The result of one run of an item.
#[derive(Debug, Default)]
pub struct Run {
    pub samples: Vec<CustomSample>,
    pub error: Option<String>,
}

/// Collectors whose items run here instead of in a `collector_loop`.
pub fn is_item_collector(name: &str) -> bool {
    ["exec", "scrape", "checks"].contains(&name)
}

enum Job {
    Exec(Box<ExecCommand>),
    Scrape(Box<scrape::Scraper>),
    Check(Box<checks::Checker>),
}

impl Job {
    fn name(&self) -> &str {
        match self {
            Job::Exec(c) => &c.name,
            Job::Scrape(s) => &s.target.name,
            Job::Check(c) => &c.check.name,
        }
    }

    fn conflicts(&self) -> Conflicts {
        match self {
            Job::Scrape(s) if s.target.honor_labels => Conflicts::Honor,
            Job::Scrape(_) => Conflicts::Export,
            _ => Conflicts::Drop,
        }
    }

    async fn run(&mut self, interval: Dur) -> Run {
        match self {
            Job::Exec(c) => exec::run(c, item_timeout(c.timeout, Dur::secs(10), interval)).await,
            Job::Scrape(s) => s.run(item_timeout(s.target.timeout, Dur::secs(5), interval)).await,
            Job::Check(c) => c.run(item_timeout(c.check.timeout, Dur::secs(10), interval)).await,
        }
    }
}

fn item_timeout(own: Option<Dur>, default: Dur, interval: Dur) -> Duration {
    own.unwrap_or(default).min(interval).duration()
}

/// The jobs of a collector with their intervals.
fn jobs(cfg: &ServerConfig, collector: &str, stats: &Arc<Stats>) -> Vec<(Job, Dur)> {
    let c = &cfg.collectors;
    match collector {
        "exec" => c
            .exec
            .commands
            .iter()
            .map(|x| (Job::Exec(Box::new(x.clone())), x.interval.or(c.exec.base.interval).unwrap_or(Dur::mins(1))))
            .collect(),
        "scrape" => {
            let make = |t: &ScrapeTarget| Job::Scrape(Box::new(scrape::Scraper::new(t.clone())));
            c.scrape
                .targets
                .iter()
                .map(|t| (make(t), t.interval.or(c.scrape.base.interval).unwrap_or(Dur::secs(30))))
                .collect()
        }
        "checks" => {
            let known = lock(&stats.checks).clone();
            let make =
                |k: &Check| Job::Check(Box::new(checks::Checker::new(k.clone(), stats.clone(), known.get(&k.name))));
            c.checks
                .checks
                .iter()
                .map(|k| (make(k), k.interval.or(c.checks.base.interval).unwrap_or(Dur::mins(1))))
                .collect()
        }
        _ => Vec::new(),
    }
}

/// Errors of a collector's items by name; the collector's status is `error` while there is one. A failing check is not
/// an error of the collector (it did its work): it is in the check list of the status report instead.
type Errors = Arc<Mutex<BTreeMap<String, String>>>;

fn result_of(errors: &BTreeMap<String, String>) -> Result<(), CollectError> {
    if errors.is_empty() {
        return Ok(());
    }
    let mut text = errors.iter().take(10).map(|(n, e)| format!("{n}: {e}")).collect::<Vec<_>>().join("; ");
    if errors.len() > 10 {
        text.push_str(&format!("; and {} more", errors.len() - 10));
    }
    Err(CollectError::Failed(text))
}

/// Starts one task per item of the enabled item collectors.
pub fn spawn(
    cfg: &ServerConfig,
    resolved: &[ResolvedCollector],
    pipeline: Arc<Mutex<Pipeline>>,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Vec<Point>>,
    shutdown: watch::Receiver<bool>,
    tasks: &mut JoinSet<()>,
) {
    let on = |n: &str| resolved.iter().any(|c| c.name == n && c.enabled);
    if on("checks") {
        // checks that are no longer configured leave the status report
        lock(&stats.checks).retain(|n, _| cfg.collectors.checks.checks.iter().any(|c| c.name == *n));
    } else {
        lock(&stats.checks).clear();
    }
    let mut started = 0u64;
    for rc in resolved.iter().filter(|c| c.enabled && is_item_collector(c.name)) {
        let errors = Errors::default();
        for (job, interval) in jobs(cfg, rc.name, &stats) {
            // the first runs are spread out so 200 items do not start in one moment
            let delay = Duration::from_millis((started * 25).min(5000));
            started += 1;
            tasks.spawn(item_loop(
                Item { collector: rc.name, job, interval, delay },
                errors.clone(),
                pipeline.clone(),
                stats.clone(),
                tx.clone(),
                shutdown.clone(),
            ));
        }
    }
}

struct Item {
    collector: &'static str,
    job: Job,
    interval: Dur,
    delay: Duration,
}

async fn item_loop(
    mut item: Item,
    errors: Errors,
    pipeline: Arc<Mutex<Pipeline>>,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Vec<Point>>,
    mut shutdown: watch::Receiver<bool>,
) {
    tokio::select! {
        _ = tokio::time::sleep(item.delay) => {}
        _ = shutdown.changed() => return,
    }
    loop {
        let started = tokio::time::Instant::now();
        let ts = now_ms();
        // a stop drops the run: its command is killed, its connections close
        let run = tokio::select! {
            r = item.job.run(item.interval) => r,
            _ = shutdown.changed() => return,
        };
        let mut out = Vec::new();
        lock(&pipeline).process_custom(ts, run.samples, item.job.conflicts(), &mut out);
        let result = {
            let mut e = lock(&errors);
            match run.error {
                Some(err) if item.collector != "checks" => e.insert(item.job.name().to_string(), err),
                _ => e.remove(item.job.name()),
            };
            result_of(&e)
        };
        let (state, reason) = match result {
            Ok(()) => ("ok", None),
            Err(CollectError::Failed(r)) => ("error", Some(r)),
            Err(e) => ("error", Some(e.to_string())),
        };
        stats.set_status(
            item.collector,
            CollectorStatus {
                state,
                reason,
                last_duration_s: started.elapsed().as_secs_f64(),
                deadline_misses: 0,
                interval_ms: item.interval.as_ms(),
            },
        );
        if !send_or_stop(&tx, out, &mut shutdown).await {
            return;
        }
        tokio::select! {
            _ = tokio::time::sleep_until(started + item.interval.duration()) => {}
            _ = shutdown.changed() => return,
        }
    }
}

/// Runs every item of `collector` once (`krm test`).
pub fn run_once(
    cfg: &ServerConfig,
    collector: &'static str,
    pipeline: &mut Pipeline,
    out: &mut Vec<Point>,
) -> Result<(), CollectError> {
    let jobs = jobs(cfg, collector, &Arc::default());
    // `krm test` may itself run inside a runtime, and one cannot block on another in the same thread
    let runs = std::thread::scope(|s| {
        s.spawn(|| {
            let rt = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .map_err(|e| CollectError::Failed(e.to_string()))?;
            Ok(rt.block_on(async {
                let mut runs = Vec::new();
                for (mut job, interval) in jobs {
                    // one run decides here
                    if let Job::Check(c) = &mut job {
                        c.check.fail_after = Some(1);
                    }
                    let run = job.run(interval).await;
                    runs.push((job.name().to_string(), job.conflicts(), run));
                }
                runs
            }))
        })
        .join()
        .unwrap_or_else(|_| Err(CollectError::Failed("the run panicked".into())))
    })?;
    let mut errors = BTreeMap::new();
    for (name, conflicts, run) in runs {
        pipeline.process_custom(now_ms(), run.samples, conflicts, out);
        if let Some(e) = run.error {
            errors.insert(name, e);
        }
    }
    result_of(&errors)
}

/// The check list of the status report (`inventory.checks`, read by the `krm.checkChanged` hook): checks that have
/// been decided.
pub fn check_report(checks: &BTreeMap<String, CheckState>) -> Vec<serde_json::Value> {
    checks
        .iter()
        .filter_map(|(name, c)| {
            let mut v = serde_json::json!({"name": name, "kind": c.kind, "up": c.up?});
            if let Some(e) = &c.error {
                v["error"] = e.clone().into();
            }
            Some(v)
        })
        .collect()
}

/// `text` cut at a character boundary.
pub(crate) fn clip(text: &str, max: usize) -> &str {
    &text[..text.floor_char_boundary(max)]
}
