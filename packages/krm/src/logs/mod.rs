//! Log tailing (26 §7.4): files ([`file`]), the systemd journal ([`journald`]) and Windows event channels
//! ([`winevent`]). Every source is a task that sends OTLP log records to the shipper together with its position, which
//! is saved once the records are delivered or in the buffer. A full channel (Ket away under the `block` policy) makes
//! the sources wait: they lose nothing, they fall behind.

pub mod file;
pub mod journald;
pub mod parse;
pub mod positions;
pub mod winevent;

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, Instant};

use opentelemetry_proto::tonic::common::v1::{InstrumentationScope, KeyValue};
use opentelemetry_proto::tonic::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};
use opentelemetry_proto::tonic::resource::v1::Resource;
use prost::Message;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinSet;

use crate::collect::selfmon::Stats;
use crate::config::custom::{LogsConfig, configured};
use crate::config::server::ServerConfig;
use crate::scheduler::{lock, now_ms};
use crate::transport::otlp::kv;
use crate::transport::{Commit, Extra};
use positions::Positions;

/// What every record's resource says about this node.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Node {
    pub monitor: String,
    pub host_name: String,
    /// Another root whose journal is read (KRM in a container).
    pub host_root: Option<PathBuf>,
}

/// Where a source sends its records, and under which name.
#[derive(Clone)]
pub struct Out {
    /// The `krm.log` attribute and the key of the saved position.
    pub name: String,
    pub labels: Vec<KeyValue>,
    pub resource: Vec<KeyValue>,
    pub stats: Arc<Stats>,
    pub positions: Arc<Positions>,
    pub tx: mpsc::Sender<Extra>,
    pub stop: watch::Receiver<bool>,
}

impl Out {
    fn key(&self) -> String {
        format!("log:{}", self.name)
    }

    pub fn position(&self) -> Option<serde_json::Value> {
        self.positions.get(&self.key())
    }

    /// Sends records and the position after them; false when the source should stop.
    pub async fn send(&mut self, mut records: Vec<LogRecord>, position: Option<serde_json::Value>) -> bool {
        if records.is_empty() && position.is_none() {
            return true;
        }
        let count = records.len() as u64;
        for r in &mut records {
            r.attributes.retain(|a| a.key != "krm.log" && !self.labels.iter().any(|l| l.key == a.key));
            r.attributes.push(kv("krm.log", &self.name));
            r.attributes.extend(self.labels.iter().cloned());
        }
        let logs = (!records.is_empty()).then(|| ResourceLogs {
            resource: Some(Resource { attributes: self.resource.clone(), ..Default::default() }),
            scope_logs: vec![ScopeLogs {
                scope: Some(InstrumentationScope {
                    name: "krm".into(),
                    version: crate::VERSION.into(),
                    ..Default::default()
                }),
                log_records: records,
                ..Default::default()
            }],
            ..Default::default()
        });
        let bytes = logs.as_ref().map_or(0, |l| l.encoded_len());
        let commit = position.map(|position| Commit { store: self.positions.clone(), key: self.key(), position });
        let sent = tokio::select! {
            r = self.tx.send(Extra::Logs { logs, bytes, commit }) => r.is_ok(),
            _ = self.stop.changed() => false,
        };
        if sent {
            self.totals(|t| t.records += count);
        }
        sent
    }

    pub fn totals(&self, f: impl FnOnce(&mut crate::collect::selfmon::LogTotals)) {
        f(lock(&self.stats.logs).entry(self.name.clone()).or_default());
    }

    pub fn failed(&self, error: Option<String>) {
        self.totals(|t| t.error = error);
    }

    /// Waits; false when the source should stop.
    pub async fn sleep(&mut self, d: Duration) -> bool {
        tokio::select! {
            _ = tokio::time::sleep(d) => true,
            _ = self.stop.changed() => false,
        }
    }
}

pub fn now_nanos() -> u64 {
    u64::try_from(now_ms()).unwrap_or(0).saturating_mul(1_000_000)
}

/// The parts of the config the sources use.
fn view(c: &ServerConfig) -> (Option<LogsConfig>, BTreeMap<String, String>) {
    let l = &c.collectors.logs;
    let on = configured(&c.collectors, "logs") && l.base.enabled != Some(false);
    (on.then(|| LogsConfig { base: Default::default(), ..l.clone() }), c.labels.clone())
}

/// Runs the configured sources until `stop`, starting them again when their config changes.
pub async fn run(
    mut cfg: watch::Receiver<Arc<ServerConfig>>,
    node: Node,
    stats: Arc<Stats>,
    positions: Arc<Positions>,
    tx: mpsc::Sender<Extra>,
    mut stop: watch::Receiver<bool>,
) {
    loop {
        let current = view(&cfg.borrow_and_update());
        let (halt, halted) = watch::channel(false);
        let mut tasks = JoinSet::new();
        // sources that are gone leave the metrics; the others keep their totals
        let names: Vec<String> = current.0.iter().flat_map(source_names).collect();
        lock(&stats.logs).retain(|n, _| names.contains(n));
        if let Some(logs) = &current.0 {
            let resource = |service: Option<&str>| {
                let mut r = vec![kv("service.name", service.unwrap_or("krm")), kv("host.name", &node.host_name)];
                r.push(kv("ket.krm.monitor", &node.monitor));
                r.extend(current.1.iter().map(|(k, v)| kv(k, v)));
                r
            };
            let out = |name: &str, service: Option<&str>, labels: &BTreeMap<String, String>| Out {
                name: name.into(),
                labels: labels.iter().map(|(k, v)| kv(k, v)).collect(),
                resource: resource(service),
                stats: stats.clone(),
                positions: positions.clone(),
                tx: tx.clone(),
                stop: halted.clone(),
            };
            for f in &logs.files {
                let o = out(&f.name, f.service.as_deref(), &f.labels);
                let poll = logs.poll_interval.map_or(Duration::from_secs(1), |d| d.duration());
                let wait = logs.rotate_wait.map_or(Duration::from_secs(30), |d| d.duration());
                tasks.spawn(tail(f.clone(), poll, wait, o));
            }
            if let Some(j) = &logs.journald {
                let program = PathBuf::from("journalctl");
                tasks.spawn(journald::run(
                    program,
                    j.clone(),
                    node.host_root.clone(),
                    out("journald", None, &BTreeMap::new()),
                ));
            }
            if let Some(w) = &logs.windows {
                tasks.spawn(winevent::run(w.clone(), out("windows", None, &BTreeMap::new())));
            }
        }
        let next = loop {
            tokio::select! {
                r = cfg.changed() => {
                    if r.is_err() {
                        // standalone: the config never changes again
                        let _ = stop.changed().await;
                        break false;
                    }
                    if view(&cfg.borrow_and_update()) != current {
                        break true;
                    }
                }
                _ = stop.changed() => break false,
            }
        };
        let _ = halt.send(true);
        while tasks.join_next().await.is_some() {}
        if !next {
            return;
        }
        // positions handed over are not committed before the next flush; the restarted sources need them now
        let (done, wait) = tokio::sync::oneshot::channel();
        if tx.send(Extra::Sync(done)).await.is_err() || wait.await.is_err() {
            return;
        }
    }
}

fn source_names(l: &LogsConfig) -> Vec<String> {
    let mut n: Vec<String> = l.files.iter().map(|f| f.name.clone()).collect();
    n.extend(l.journald.is_some().then(|| "journald".into()));
    n.extend(l.windows.is_some().then(|| "windows".into()));
    n
}

async fn tail(cfg: crate::config::custom::LogFile, poll: Duration, rotate_wait: Duration, mut out: Out) {
    let mut source = match file::FileSource::new(cfg, rotate_wait, out.position(), Instant::now()) {
        Ok(s) => s,
        Err(e) => return out.failed(Some(e)),
    };
    loop {
        let read = tokio::task::spawn_blocking(move || {
            let p = source.poll(Instant::now(), now_nanos());
            (source, p)
        });
        let Ok((back, p)) = read.await else { return out.failed(Some("reading the files panicked".into())) };
        source = back;
        out.totals(|t| {
            t.bytes += p.bytes;
            t.filtered += p.filtered;
            t.lag = p.lag;
            t.error = p.error;
        });
        let empty = p.records.is_empty();
        if !out.send(p.records, p.positions).await {
            return;
        }
        // with a backlog the rate limit sets the pace
        let pause = match (p.more, empty) {
            (true, false) => Duration::from_millis(10),
            (true, true) => Duration::from_millis(100).min(poll),
            _ => poll,
        };
        if !out.sleep(pause).await {
            return;
        }
    }
}
