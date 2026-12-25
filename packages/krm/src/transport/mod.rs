//! Transport (26 §8): the shipper turns points into batches (flush every `flush_interval` ±10 % jitter, or at
//! `max_batch_series` series, `max_batch_bytes` estimated bytes or 50 000 points), sends them natively or as OTLP, and
//! keeps every batch it could not deliver in the offline buffer, resent in `seq` order and paced at
//! `buffer.resend_rate` × the flush rate (at most 10 batches/s).
//!
//! Responses: `2xx` delivered; `429`/`503`/`5xx`/network errors back off (`Retry-After`, else 1 s doubling to 60 s)
//! and buffer; `401`/`403` stop sending until the token changes (batches keep buffering under the drop policy); `413`
//! sends the batch as halves and halves the batch limits until the next config; `426` stops sending for 10 minutes;
//! any other `4xx` drops the batch (counted as a send error).

pub mod client;
pub mod otlp;

use std::collections::{BTreeMap, BTreeSet, HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use opentelemetry_proto::tonic::logs::v1::ResourceLogs;
use prost::Message;
use serde::Serialize;
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::buffer::{Buffer, Push};
use crate::collect::selfmon::Stats;
use crate::config::ServerConfig;
use crate::config::server::Compression;
use crate::logs::positions::Positions;
use crate::proto::{self, AgentStats, Batch, OtlpRequest, Signal};
use crate::scheduler::now_ms;
use crate::series::Point;

/// The server's per-batch point limit (26 §8.2).
pub const MAX_BATCH_POINTS: usize = 50_000;
/// The server's per-monitor batch rate (26 §8.2).
const MIN_RESEND_GAP: Duration = Duration::from_millis(100);
const MAX_BACKOFF: Duration = Duration::from_secs(60);
const UNSUPPORTED_PAUSE: Duration = Duration::from_secs(600);
/// Label values collected into the status inventory, per dimension.
const INVENTORY_DIMS: &[(&str, &str)] = &[
    ("cpu", "cpus"),
    ("mountpoint", "mounts"),
    ("device", "devices"),
    ("interface", "interfaces"),
    ("sensor", "sensors"),
    ("process.name", "processes"),
    ("container.name", "containers"),
    ("container.image.name", "images"),
    ("gpu", "gpus"),
    ("unit", "units"),
    ("service", "services"),
];
const INVENTORY_CAP: usize = 256;

/// What travels besides points: tailed logs and what the local OTLP receiver took (26 §7.4, §7.5).
#[derive(Debug)]
pub enum Extra {
    /// Log records of one source. `commit` is remembered once they are delivered or safe in the buffer; `logs` is
    /// `None` when a source only moved on.
    Logs {
        logs: Option<ResourceLogs>,
        bytes: usize,
        commit: Option<Commit>,
    },
    Otlp(OtlpRequest),
    /// Flushes and saves the positions, then answers.
    Sync(tokio::sync::oneshot::Sender<()>),
}

/// The position of a log source after the records it came with.
#[derive(Debug, Clone)]
pub struct Commit {
    pub store: Arc<Positions>,
    pub key: String,
    pub position: serde_json::Value,
}

/// What a send came to.
#[derive(Debug, Clone, PartialEq)]
pub enum Outcome {
    Ok {
        config_version: Option<String>,
        duplicate: bool,
    },
    /// Keep the batch and back off (`Retry-After` when given).
    Retry(Option<Duration>, String),
    /// `401`/`403`: stop sending until the token changes.
    Unauthorized(String),
    /// `413`: send halves.
    TooLarge,
    /// `426`: this agent's protocol is not served.
    Unsupported(String),
    /// Another `4xx`: the batch is refused for good.
    Rejected(String),
}

/// HTTP status → outcome.
pub fn classify(status: u16, retry_after: Option<Duration>, msg: &str) -> Outcome {
    match status {
        200..=299 => Outcome::Ok { config_version: None, duplicate: false },
        401 | 403 => Outcome::Unauthorized(format!("HTTP {status}: {msg}")),
        413 => Outcome::TooLarge,
        426 => Outcome::Unsupported(format!("HTTP 426: {msg}")),
        408 | 425 | 429 | 500..=599 => Outcome::Retry(retry_after, format!("HTTP {status}: {msg}")),
        _ => Outcome::Rejected(format!("HTTP {status}: {msg}")),
    }
}

/// Where batches go.
pub enum Sender {
    Native { api: client::Api, compression: Compression },
    Otlp(Box<otlp::OtlpSender>),
}

impl Sender {
    pub async fn send(&mut self, batch: &Batch) -> Outcome {
        match self {
            Sender::Native { api, compression } => match proto::compress(&batch.encode_to_vec(), *compression) {
                Ok((body, enc)) => api.ingest(body, enc).await,
                Err(e) => Outcome::Rejected(format!("compress: {e}")),
            },
            Sender::Otlp(o) => o.send(batch).await,
        }
    }

    /// Native sends wait for the hello; OTLP to a collector does not.
    fn needs_hello(&self) -> bool {
        matches!(self, Sender::Native { .. })
    }

    pub fn mode(&self) -> &'static str {
        match self {
            Sender::Native { .. } => "native",
            Sender::Otlp(_) => "otlp",
        }
    }
}

/// Transport state for the status report and the Nodes page.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct TransportStatus {
    pub mode: &'static str,
    /// `connecting`, `ok`, `backoff`, `unauthorized` or `protocol_unsupported`.
    pub state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_success_ms: Option<i64>,
}

/// State the agent's tasks share.
#[derive(Debug, Default)]
pub struct Shared {
    pub stats: Arc<Stats>,
    /// The `krv_` id of the applied config ("" before one).
    pub config_version: Mutex<String>,
    pub clock_offset_ms: AtomicI64,
    /// True once the hello succeeded (native sends wait for it).
    pub connected: AtomicBool,
    pub token: Mutex<Option<String>>,
    /// Bumped whenever the token changes; a stopped shipper resumes.
    pub token_epoch: AtomicU64,
    pub transport: Mutex<TransportStatus>,
    pub inventory: Mutex<BTreeMap<&'static str, BTreeSet<String>>>,
    pub buffer: Mutex<crate::buffer::BufferStats>,
    pub last_seq: AtomicU64,
}

impl Shared {
    pub fn new(stats: Arc<Stats>) -> Self {
        Self { stats, ..Default::default() }
    }

    pub fn set_token(&self, t: Option<String>) {
        let mut cur = self.token.lock().unwrap_or_else(|p| p.into_inner());
        if *cur != t {
            *cur = t;
            self.token_epoch.fetch_add(1, Ordering::SeqCst);
        }
    }

    pub fn token(&self) -> Option<String> {
        self.token.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    fn set_transport(&self, f: impl FnOnce(&mut TransportStatus)) {
        f(&mut self.transport.lock().unwrap_or_else(|p| p.into_inner()));
    }
}

/// Builds the sender for a config (called again when the transport config or the token changes).
pub type MakeSender = Box<dyn Fn(&ServerConfig, &Shared) -> Result<Sender, String> + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum State {
    Ready,
    Backoff(Instant),
    Stopped { epoch: u64, until: Option<Instant> },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Delivery {
    Delivered,
    Keep,
    Drop,
}

pub struct Shipper {
    buffer: Buffer,
    sender: Option<Sender>,
    make: MakeSender,
    shared: Arc<Shared>,
    cfg: Arc<ServerConfig>,
    pending: Vec<Point>,
    pending_series: HashSet<u64>,
    pending_bytes: usize,
    pending_logs: Vec<ResourceLogs>,
    /// One merged request per signal.
    pending_otlp: BTreeMap<Signal, OtlpRequest>,
    /// Positions of `pending_logs`, and of flushed logs that are still held.
    commits: Vec<Commit>,
    extras: Option<mpsc::Receiver<Extra>>,
    inventory_seen: HashSet<u64>,
    /// Batches the full buffer refused under `block`, oldest first; nothing is taken while one waits.
    held: VecDeque<Batch>,
    state: State,
    backoff: Duration,
    /// 413 halvings applied to the batch limits.
    scale: u32,
    next_flush: Instant,
    next_resend: Instant,
    epoch: u64,
    /// The config version batches carry: taken from `Shared` when a config arrives, after the pending points of the
    /// previous one were flushed.
    version: String,
}

impl Shipper {
    pub fn new(buffer: Buffer, make: MakeSender, shared: Arc<Shared>, cfg: Arc<ServerConfig>) -> Self {
        let now = Instant::now();
        let mut s = Self {
            buffer,
            sender: None,
            make,
            shared,
            cfg,
            pending: Vec::new(),
            pending_series: HashSet::new(),
            pending_bytes: 0,
            pending_logs: Vec::new(),
            pending_otlp: BTreeMap::new(),
            commits: Vec::new(),
            extras: None,
            inventory_seen: HashSet::new(),
            held: VecDeque::new(),
            state: State::Ready,
            backoff: Duration::from_secs(1),
            scale: 0,
            next_flush: now,
            next_resend: now,
            epoch: 0,
            version: String::new(),
        };
        s.version = s.shared.config_version.lock().unwrap_or_else(|p| p.into_inner()).clone();
        s.schedule_flush();
        s.rebuild_sender();
        s.publish();
        s
    }

    /// Also takes logs and local OTLP data from `rx`.
    pub fn with_extras(mut self, rx: mpsc::Receiver<Extra>) -> Self {
        self.extras = Some(rx);
        self
    }

    fn rebuild_sender(&mut self) {
        self.epoch = self.shared.token_epoch.load(Ordering::SeqCst);
        match (self.make)(&self.cfg, &self.shared) {
            Ok(s) => {
                let mode = s.mode();
                self.shared.set_transport(|t| t.mode = mode);
                self.sender = Some(s);
            }
            Err(e) => {
                eprintln!("krm: transport: {e}");
                self.shared.set_transport(|t| t.last_error = Some(e));
                self.sender = None;
            }
        }
    }

    fn schedule_flush(&mut self) {
        let base = self.cfg.flush_interval.duration().as_secs_f64();
        // ±10 % so a fleet does not flush in lockstep
        let jitter = 0.9 + 0.2 * (proto::random_u64() % 10_000) as f64 / 10_000.0;
        self.next_flush = Instant::now() + Duration::from_secs_f64(base * jitter);
    }

    fn resend_gap(&self) -> Duration {
        let rate = self.cfg.buffer.resend_rate.max(0.001);
        Duration::from_secs_f64(self.cfg.flush_interval.duration().as_secs_f64() / rate).max(MIN_RESEND_GAP)
    }

    fn limit(&self, v: usize) -> usize {
        (v >> self.scale.min(16)).max(1)
    }

    fn full(&self) -> bool {
        self.pending_series.len() >= self.limit(self.cfg.max_batch_series as usize)
            || self.pending_bytes >= self.limit(self.cfg.max_batch_bytes as usize)
            || self.pending.len() >= self.limit(MAX_BATCH_POINTS)
    }

    fn add(&mut self, points: Vec<Point>) {
        for p in points {
            let s = &p.series;
            if self.pending_series.insert(s.hash) {
                self.pending_bytes +=
                    16 + s.name.len() + s.labels.iter().map(|(k, v)| k.len() + v.len() + 4).sum::<usize>();
            }
            self.pending_bytes += 24;
            if self.inventory_seen.len() < 100_000 && self.inventory_seen.insert(s.hash) {
                let mut inv = self.shared.inventory.lock().unwrap_or_else(|p| p.into_inner());
                for (label, dim) in INVENTORY_DIMS {
                    if let Some((_, v)) = s.labels.iter().find(|(k, _)| k == label) {
                        let set = inv.entry(dim).or_default();
                        if set.len() < INVENTORY_CAP {
                            set.insert(v.clone());
                        }
                    }
                }
            }
            self.pending.push(p);
        }
    }

    fn add_extra(&mut self, e: Extra) {
        match e {
            Extra::Logs { logs, bytes, commit } => {
                self.pending_logs.extend(logs);
                self.pending_bytes += bytes;
                if let Some(c) = commit {
                    // a later position of a source covers its earlier ones
                    self.commits.retain(|o| o.key != c.key);
                    self.commits.push(c);
                }
            }
            Extra::Otlp(r) => {
                self.pending_bytes += r.body.len();
                match self.pending_otlp.entry(r.signal()) {
                    std::collections::btree_map::Entry::Occupied(mut o) => o.get_mut().append(r),
                    std::collections::btree_map::Entry::Vacant(v) => {
                        v.insert(r);
                    }
                }
            }
            // at shutdown: the last flush follows
            Extra::Sync(_) => {}
        }
    }

    /// Remembers the log positions whose records are delivered or in the buffer.
    fn settle(&mut self) {
        if self.held.is_empty() && self.pending_logs.is_empty() && !self.commits.is_empty() {
            Positions::commit(std::mem::take(&mut self.commits));
        }
    }

    fn agent_stats(&self) -> AgentStats {
        let s = &self.shared.stats;
        let l = |a: &AtomicU64| a.load(Ordering::Relaxed);
        AgentStats {
            points_collected: l(&s.points),
            series_active: l(&s.series_active),
            series_dropped: l(&s.series_dropped),
            buffer_bytes: self.buffer.bytes(),
            buffer_batches: self.buffer.len() as u64,
            dropped_batches: self.buffer.dropped_batches,
            dropped_points: self.buffer.dropped_points,
            send_errors: l(&s.send_errors),
            resent_batches: l(&s.resent_batches),
        }
    }

    fn ready(&mut self) -> bool {
        let now = Instant::now();
        match self.state {
            State::Ready => {}
            State::Backoff(until) if now >= until => self.state = State::Ready,
            State::Backoff(_) => return false,
            State::Stopped { epoch, until } => {
                let changed = self.shared.token_epoch.load(Ordering::SeqCst) != epoch;
                if changed || until.is_some_and(|u| now >= u) {
                    self.state = State::Ready;
                } else {
                    return false;
                }
            }
        }
        if self.shared.token_epoch.load(Ordering::SeqCst) != self.epoch {
            self.rebuild_sender();
        }
        self.sender.as_ref().is_some_and(|s| !s.needs_hello() || self.shared.connected.load(Ordering::SeqCst))
    }

    /// Builds batches from what is pending (none when empty) and delivers or buffers them: the points and logs
    /// together, then what the local OTLP receiver took, one batch per signal.
    async fn flush(&mut self, closing: bool) {
        self.schedule_flush();
        self.pending_bytes = 0;
        if !self.pending.is_empty() || !self.pending_logs.is_empty() {
            let points = std::mem::take(&mut self.pending);
            self.pending_series.clear();
            let logs = std::mem::take(&mut self.pending_logs);
            self.ship(&points, logs, Vec::new(), closing).await;
        }
        for (_, request) in std::mem::take(&mut self.pending_otlp) {
            self.ship(&[], Vec::new(), vec![request], closing).await;
        }
        self.settle();
    }

    async fn ship(&mut self, points: &[Point], mut logs: Vec<ResourceLogs>, otlp: Vec<OtlpRequest>, closing: bool) {
        let seq = self.buffer.last_seq() + 1;
        if let Err(e) = self.buffer.note_seq(seq) {
            eprintln!("krm: buffer: {e}");
        }
        self.shared.last_seq.store(seq, Ordering::Relaxed);
        let now = now_ms();
        let offset = if self.cfg.agent.clock.correct { self.shared.clock_offset_ms.load(Ordering::Relaxed) } else { 0 };
        if offset != 0 {
            for r in logs.iter_mut().flat_map(|l| &mut l.scope_logs).flat_map(|s| &mut s.log_records) {
                r.observed_time_unix_nano = shift(r.observed_time_unix_nano, offset);
                r.time_unix_nano = shift(r.time_unix_nano, offset);
            }
        }
        let id = proto::new_batch_id(now);
        let mut batch = proto::build_batch(seq, id, now + offset, &self.version, points, offset);
        batch.logs = logs;
        batch.otlp = otlp;
        batch.stats = Some(self.agent_stats());
        // strict order: nothing overtakes buffered batches unless live_first
        let behind = !self.held.is_empty() || (!self.cfg.buffer.live_first && !self.buffer.is_empty());
        if closing || behind || !self.ready() {
            self.store_one(batch);
        } else {
            match self.deliver(&batch).await {
                Delivery::Delivered | Delivery::Drop => {}
                Delivery::Keep => {
                    self.store_one(batch);
                }
            }
        }
        self.publish();
    }

    /// Buffers a batch; false when the full buffer refused it under `block` and it is held at the back.
    fn store_one(&mut self, batch: Batch) -> bool {
        if !self.held.is_empty() {
            self.held.push_back(batch);
            return false;
        }
        match self.buffer.push(batch.seq, now_ms(), batch.point_count(), &batch.encode_to_vec()) {
            Ok(Push::Stored | Push::Dropped) => {}
            Ok(Push::Full) => {
                self.held.push_back(batch);
                return false;
            }
            Err(e) => {
                eprintln!("krm: buffer write failed, batch {} dropped: {e}", batch.seq);
                self.buffer.dropped_batches += 1;
                self.buffer.dropped_points += u64::from(batch.point_count());
            }
        }
        true
    }

    /// Moves held batches into the buffer while there is room.
    fn unhold(&mut self) {
        let mut held = std::mem::take(&mut self.held);
        while let Some(b) = held.pop_front() {
            if !self.store_one(b) {
                break;
            }
        }
        self.held.append(&mut held);
        self.settle();
    }

    async fn deliver(&mut self, batch: &Batch) -> Delivery {
        let Some(sender) = self.sender.as_mut() else { return Delivery::Keep };
        let outcome = sender.send(batch).await;
        match outcome {
            Outcome::Ok { config_version, duplicate } => {
                self.backoff = Duration::from_secs(1);
                self.shared.stats.batches_sent.fetch_add(1, Ordering::Relaxed);
                if duplicate {
                    self.shared.stats.duplicates.fetch_add(1, Ordering::Relaxed);
                }
                let _ = config_version; // the long poll delivers the config itself
                self.shared.set_transport(|t| {
                    t.state = "ok";
                    t.last_error = None;
                    t.last_success_ms = Some(now_ms());
                });
                Delivery::Delivered
            }
            Outcome::TooLarge => {
                self.scale = (self.scale + 1).min(16);
                let Some((a, b)) = batch.halves() else {
                    self.error("HTTP 413: a single point is over the server's limit; dropped".into());
                    return Delivery::Drop;
                };
                match Box::pin(self.deliver(&a)).await {
                    Delivery::Keep => Delivery::Keep,
                    _ => match Box::pin(self.deliver(&b)).await {
                        Delivery::Keep => Delivery::Keep,
                        _ => Delivery::Delivered,
                    },
                }
            }
            Outcome::Retry(after, msg) => {
                let wait = after.map(|a| a.min(UNSUPPORTED_PAUSE)).unwrap_or(self.backoff);
                self.backoff = (self.backoff * 2).min(MAX_BACKOFF);
                self.state = State::Backoff(Instant::now() + wait);
                self.shared.set_transport(|t| t.state = "backoff");
                self.error(msg);
                Delivery::Keep
            }
            Outcome::Unauthorized(msg) => {
                self.state = State::Stopped { epoch: self.shared.token_epoch.load(Ordering::SeqCst), until: None };
                self.shared.set_transport(|t| t.state = "unauthorized");
                self.error(msg);
                Delivery::Keep
            }
            Outcome::Unsupported(msg) => {
                self.state = State::Stopped {
                    epoch: self.shared.token_epoch.load(Ordering::SeqCst),
                    until: Some(Instant::now() + UNSUPPORTED_PAUSE),
                };
                self.shared.set_transport(|t| t.state = "protocol_unsupported");
                self.error(msg);
                Delivery::Keep
            }
            Outcome::Rejected(msg) => {
                self.error(format!("batch {} refused: {msg}", batch.seq));
                Delivery::Drop
            }
        }
    }

    fn error(&self, msg: String) {
        self.shared.stats.send_errors.fetch_add(1, Ordering::Relaxed);
        eprintln!("krm: send: {}", crate::hint::with_fix(&msg));
        self.shared.set_transport(|t| t.last_error = Some(msg));
    }

    /// Sends the oldest buffered batch when the pace allows.
    async fn resend(&mut self) {
        if self.buffer.is_empty() || Instant::now() < self.next_resend || !self.ready() {
            return;
        }
        self.next_resend = Instant::now() + self.resend_gap();
        let rec = match self.buffer.front() {
            Ok(Some(r)) => r,
            Ok(None) => return,
            Err(e) => {
                eprintln!("krm: buffer read: {e}");
                return;
            }
        };
        let done = match proto::decode(&rec.batch) {
            Ok(batch) => self.deliver(&batch).await != Delivery::Keep,
            Err(e) => {
                eprintln!("krm: buffered batch {} unreadable, dropped: {e}", rec.seq);
                self.buffer.dropped_batches += 1;
                self.buffer.dropped_points += u64::from(rec.points);
                true
            }
        };
        if done {
            self.shared.stats.resent_batches.fetch_add(1, Ordering::Relaxed);
            if let Err(e) = self.buffer.ack_front() {
                eprintln!("krm: buffer: {e}");
            }
            self.unhold();
        }
        self.publish();
    }

    fn publish(&self) {
        let s = &self.shared.stats;
        s.buffer_bytes.store(self.buffer.bytes(), Ordering::Relaxed);
        s.buffer_batches.store(self.buffer.len() as u64, Ordering::Relaxed);
        s.dropped_batches.store(self.buffer.dropped_batches, Ordering::Relaxed);
        s.dropped_points.store(self.buffer.dropped_points, Ordering::Relaxed);
        *self.shared.buffer.lock().unwrap_or_else(|p| p.into_inner()) = self.buffer.stats(now_ms());
    }

    fn apply(&mut self, cfg: Arc<ServerConfig>) {
        let transport_changed = cfg.transport != self.cfg.transport || cfg.compression != self.cfg.compression;
        let flush_changed = cfg.flush_interval != self.cfg.flush_interval;
        self.buffer.set_limits(cfg.buffer.clone());
        self.cfg = cfg;
        self.scale = 0;
        if transport_changed {
            self.rebuild_sender();
            self.state = State::Ready;
        }
        if flush_changed {
            self.schedule_flush();
        }
    }

    fn wake_at(&self) -> Instant {
        let mut t = self.next_flush;
        if !self.buffer.is_empty() {
            t = t.min(self.next_resend);
        }
        // re-check the token, the hello and the buffer sync at least every second
        t.min(Instant::now() + Duration::from_secs(1))
    }

    /// Runs until every sender of `points` is gone (the collectors stopped); the pending points and a held batch
    /// then go to the buffer, which is returned.
    pub async fn run(
        mut self,
        mut points: mpsc::Receiver<Vec<Point>>,
        mut cfg: watch::Receiver<Arc<ServerConfig>>,
    ) -> Buffer {
        let mut cfg_open = true;
        let mut extras = self.extras.take();
        loop {
            let taking = self.held.is_empty();
            tokio::select! {
                biased;
                r = cfg.changed(), if cfg_open => {
                    if r.is_ok() {
                        let c = cfg.borrow_and_update().clone();
                        self.flush(false).await;
                        self.version = self.shared.config_version.lock().unwrap_or_else(|p| p.into_inner()).clone();
                        self.apply(c);
                    } else {
                        cfg_open = false;
                    }
                }
                p = points.recv(), if taking => match p {
                    Some(p) => {
                        self.add(p);
                        if self.full() {
                            self.flush(false).await;
                        }
                    }
                    None => break,
                },
                e = next_extra(&mut extras), if taking && extras.is_some() => match e {
                    Some(Extra::Sync(done)) => {
                        self.flush(false).await;
                        let _ = done.send(());
                    }
                    Some(e) => {
                        self.add_extra(e);
                        if self.full() {
                            self.flush(false).await;
                        }
                    }
                    None => extras = None,
                },
                _ = tokio::time::sleep_until(self.wake_at()) => {
                    if Instant::now() >= self.next_flush {
                        self.flush(false).await;
                    }
                    self.resend().await;
                    if let Err(e) = self.buffer.sync() {
                        eprintln!("krm: buffer sync: {e}");
                    }
                    self.publish();
                    // under `block` with a held batch the channel is not read, so look for the collectors' exit here
                    if !taking && points.is_closed() {
                        break;
                    }
                }
            }
        }
        while let Ok(p) = points.try_recv() {
            self.add(p);
        }
        while let Some(Ok(e)) = extras.as_mut().map(|x| x.try_recv()) {
            self.add_extra(e);
        }
        self.flush(true).await;
        self.unhold();
        for h in std::mem::take(&mut self.held) {
            eprintln!("krm: buffer full (block policy) at shutdown; batch {} lost", h.seq);
            self.buffer.dropped_batches += 1;
            self.buffer.dropped_points += u64::from(h.point_count());
        }
        let _ = self.buffer.sync();
        self.publish();
        self.buffer
    }
}

async fn next_extra(rx: &mut Option<mpsc::Receiver<Extra>>) -> Option<Extra> {
    match rx {
        Some(rx) => rx.recv().await,
        None => None,
    }
}

/// A record time moved by the clock offset; 0 means the record has none.
fn shift(nanos: u64, offset_ms: i64) -> u64 {
    if nanos == 0 { 0 } else { nanos.saturating_add_signed(offset_ms.saturating_mul(1_000_000)) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_statuses() {
        assert!(matches!(classify(200, None, ""), Outcome::Ok { .. }));
        assert_eq!(
            classify(429, Some(Duration::from_secs(3)), "slow"),
            Outcome::Retry(Some(Duration::from_secs(3)), "HTTP 429: slow".into())
        );
        assert!(matches!(classify(503, None, ""), Outcome::Retry(None, _)));
        assert!(matches!(classify(500, None, ""), Outcome::Retry(None, _)));
        assert!(matches!(classify(401, None, ""), Outcome::Unauthorized(_)));
        assert!(matches!(classify(403, None, ""), Outcome::Unauthorized(_)));
        assert_eq!(classify(413, None, ""), Outcome::TooLarge);
        assert!(matches!(classify(426, None, ""), Outcome::Unsupported(_)));
        assert!(matches!(classify(400, None, ""), Outcome::Rejected(_)));
    }
}
