//! `krm run` (26 §5.2, §8, §9.3): the collectors, the shipper and, with a Ket endpoint, the agent API: the hello
//! (protocol range, inventory basics, local overrides; enrollment returns the monitor's own token), the config long
//! poll whose new versions apply live (collectors restart in place only when collection changed; transport and
//! buffer changes reach the shipper directly) and are acked with the overrides report, and the status report every
//! `status_interval_s` and on change.
//!
//! Without an endpoint, `[standalone]` is the config: OTLP to `transport.otlp.endpoint` with the offline buffer, or
//! JSON lines on stdout when no OTLP endpoint is set.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};

use crate::buffer::Buffer;
use crate::collect::Host;
use crate::collect::selfmon::Stats;
use crate::config::server::TransportMode;
use crate::config::{Bootstrap, Endpoint, ServerConfig, overrides};
use crate::custom::check_report;
use crate::logs::{self, positions::Positions};
use crate::otlp_local;
use crate::scheduler::{self, Sink, StdoutSink, now_ms};
use crate::series::Point;
use crate::transport::client::{self, Api, ApiError, ConfigVersion};
use crate::transport::otlp::{KetTarget, NodeInfo, OtlpSender};
use crate::transport::{MakeSender, Outcome, Sender, Shared, Shipper};

/// Long-poll wait when the hello names none.
const POLL_WAIT_S: u64 = 55;
const STATUS_INTERVAL_S: u64 = 60;
/// How often a status change is looked for.
const STATUS_CHECK: Duration = Duration::from_secs(5);
/// How often the token is re-read while Ket refuses it.
const TOKEN_RECHECK: Duration = Duration::from_secs(30);
/// Clock offsets under this are noise, not skew.
const MIN_SKEW_MS: i64 = 1000;

pub struct Options {
    pub host: Arc<dyn Host>,
    pub host_name: String,
    pub buffer_dir: PathBuf,
    /// Long-poll wait override (tests); the hello's `poll_wait_s` otherwise.
    pub poll_wait_s: Option<u64>,
    /// Status interval override (tests).
    pub status_interval: Option<Duration>,
}

impl Options {
    pub fn new(b: &Bootstrap, host: Arc<dyn Host>, host_name: String) -> Self {
        Self {
            host,
            host_name,
            buffer_dir: b.buffer_dir.clone().unwrap_or_else(crate::buffer::default_dir),
            poll_wait_s: None,
            status_interval: None,
        }
    }
}

/// Where an enrollment's monitor token is kept: `token_file`, else `token` next to the buffer directory.
pub fn token_path(b: &Bootstrap, buffer_dir: &Path) -> PathBuf {
    b.token_file.clone().unwrap_or_else(|| buffer_dir.parent().unwrap_or(buffer_dir).join("token"))
}

/// The token to use: a saved enrollment token wins over an inline `token`; `token_file` is read fresh.
pub fn current_token(b: &Bootstrap, buffer_dir: &Path) -> Option<String> {
    if b.token_file.is_none()
        && let Ok(s) = std::fs::read_to_string(token_path(b, buffer_dir))
        && !s.trim().is_empty()
    {
        return Some(s.trim().to_string());
    }
    b.token().ok().flatten().filter(|t| !t.is_empty())
}

fn save_token(path: &Path, token: &str) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
    // the handle keeps its write access after the ACL is narrowed below
    let mut f = opts.open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // an existing file keeps its old mode through open
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    #[cfg(windows)]
    restrict_acl(path)?;
    std::io::Write::write_all(&mut f, format!("{token}\n").as_bytes())
}

/// Replaces the inherited ACL (ProgramData grants Users read) with SYSTEM, Administrators and the owner only.
#[cfg(windows)]
fn restrict_acl(path: &Path) -> std::io::Result<()> {
    let out = std::process::Command::new("icacls")
        .arg(path)
        .args(["/inheritance:r", "/grant:r", "*S-1-5-18:F", "*S-1-5-32-544:F", "*S-1-3-4:F"])
        .output()?;
    if out.status.success() {
        Ok(())
    } else {
        Err(std::io::Error::other(format!("icacls: {}", String::from_utf8_lossy(&out.stderr).trim())))
    }
}

fn hex_hash(s: &str) -> String {
    format!("{:016x}", crate::series::series_hash("krm.machine", &[("id".into(), s.trim().to_string())]))
}

/// Hash of the machine id (`/etc/machine-id`, `/var/lib/dbus/machine-id`, FreeBSD `/etc/hostid`), else of the host name.
pub fn machine_id_hash(host_root: Option<&Path>, host_name: &str) -> String {
    let root = host_root.unwrap_or(Path::new("/"));
    ["etc/machine-id", "var/lib/dbus/machine-id", "etc/hostid"]
        .iter()
        .filter(|_| cfg!(unix))
        .find_map(|p| std::fs::read_to_string(root.join(p)).ok().filter(|s| !s.trim().is_empty()))
        .map_or_else(|| hex_hash(host_name), |id| hex_hash(&id))
}

/// Linux `boot_id`, else the boot time.
pub fn boot_id(host_root: Option<&Path>) -> String {
    let root = host_root.unwrap_or(Path::new("/"));
    std::fs::read_to_string(root.join("proc/sys/kernel/random/boot_id"))
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|_| sysinfo::System::boot_time().map(|t| t.to_string()).unwrap_or_default())
}

/// The parts of a config the collectors use; a change elsewhere (transport, buffer, retention) leaves them running.
fn collection_view(c: &ServerConfig) -> ServerConfig {
    let d = ServerConfig::default();
    ServerConfig {
        max_batch_series: d.max_batch_series,
        max_batch_bytes: d.max_batch_bytes,
        compression: d.compression,
        retention: d.retention,
        buffer: d.buffer,
        transport: d.transport,
        lock: d.lock,
        ..c.clone()
    }
}

/// Validates a config Ket sent and applies the local overrides to it.
pub fn resolve(v: &Value, b: &Bootstrap) -> Result<(ServerConfig, overrides::OverridesReport), String> {
    let c: ServerConfig = serde_json::from_value(v.clone()).map_err(|e| e.to_string())?;
    let errs = c.validate();
    if !errs.is_empty() {
        return Err(errs.join("; "));
    }
    Ok(overrides::apply(&c, &b.overrides))
}

pub async fn run(b: Bootstrap, opts: Options, mut shutdown: watch::Receiver<bool>) -> Result<(), String> {
    let ep = b.endpoint()?;
    let (local, report, _) = crate::config::local_effective(&b)?;
    for i in &report.ignored {
        eprintln!("krm: override {} ignored ({})", i.key, i.reason);
    }
    let monitor = b.monitor_name();
    let stats = Arc::new(Stats::default());
    let standalone = ep == Endpoint::Standalone;
    if standalone && !(local.transport.mode == TransportMode::Otlp && local.transport.otlp.endpoint.is_some()) {
        return run_stdout(local, monitor, opts, stats, shutdown).await;
    }
    let shared = Arc::new(Shared::new(stats.clone()));
    shared.set_token(current_token(&b, &opts.buffer_dir));
    let (buffer, rec) = Buffer::open(&opts.buffer_dir, local.buffer.clone())
        .map_err(|e| format!("buffer {}: {e}", opts.buffer_dir.display()))?;
    if rec.truncated_bytes > 0 {
        eprintln!("krm: buffer: cut {} bytes of a torn write", rec.truncated_bytes);
    }
    let client = client::http_client(&b, &ep)?;
    let base = client::base_url(&ep);
    let make = make_sender(&b, &ep, client.clone(), base.clone(), monitor.clone(), opts.host_name.clone());
    let local = Arc::new(local);
    let (cfg_tx, cfg_rx) = watch::channel(local.clone());
    let (pt_tx, pt_rx) = mpsc::channel::<Vec<Point>>(64);

    // logs and local OTLP data take their own way to the shipper: another collection config does not restart them
    let (extra_tx, extra_rx) = mpsc::channel(16);
    let (extra_stop, extra_stopped) = watch::channel(false);
    let node =
        logs::Node { monitor: monitor.clone(), host_name: opts.host_name.clone(), host_root: b.host_root.clone() };
    let tail = tokio::spawn(logs::run(
        cfg_rx.clone(),
        node.clone(),
        stats.clone(),
        Positions::open(&opts.buffer_dir),
        extra_tx.clone(),
        extra_stopped.clone(),
    ));
    let receiver = tokio::spawn(otlp_local::run(cfg_rx.clone(), node, stats.clone(), extra_tx, extra_stopped));
    let shipper = Shipper::new(buffer, make, shared.clone(), local.clone()).with_extras(extra_rx);
    let ship = tokio::spawn(shipper.run(pt_rx, cfg_rx.clone()));
    let (collect_stop, collect_stop_rx) = watch::channel(false);
    let collect = tokio::spawn(collect_loop(
        cfg_rx.clone(),
        monitor.clone(),
        opts.host_name.clone(),
        opts.host.clone(),
        stats.clone(),
        pt_tx,
        collect_stop_rx,
    ));
    let mut side = tokio::task::JoinSet::new();
    if standalone {
        shared.connected.store(true, Ordering::SeqCst);
    } else {
        let api = Api::new(client, base, shared.token(), local.transport.timeout.duration());
        let ctl = Control {
            b: b.clone(),
            opts_dir: opts.buffer_dir.clone(),
            shared: shared.clone(),
            cfg_tx,
            monitor,
            host_name: opts.host_name.clone(),
        };
        let (status_tx, status_rx) = watch::channel(STATUS_INTERVAL_S);
        side.spawn(ctl.run(api.clone(), opts.poll_wait_s, status_tx));
        side.spawn(status_loop(
            api,
            shared.clone(),
            status_rx,
            opts.status_interval,
            b.clone(),
            opts.buffer_dir.clone(),
        ));
    }
    let _ = shutdown.changed().await;
    side.abort_all();
    let _ = extra_stop.send(true);
    let _ = tokio::join!(tail, receiver);
    let _ = collect_stop.send(true);
    let _ = collect.await;
    // the points channel closes with the last scheduler; the shipper buffers what is left and returns
    let _ = ship.await;
    Ok(())
}

async fn run_stdout(
    cfg: ServerConfig,
    monitor: String,
    opts: Options,
    stats: Arc<Stats>,
    mut shutdown: watch::Receiver<bool>,
) -> Result<(), String> {
    eprintln!("krm {}: monitor {monitor}, points as JSON lines on stdout", crate::VERSION);
    for name in ["logs", "otlp_local"] {
        if cfg.resolve().iter().any(|c| c.name == name && c.enabled) {
            eprintln!("krm: {name} needs somewhere to send: set endpoint, or transport.otlp.endpoint in [standalone]");
        }
    }
    let (tx, mut rx) = mpsc::channel(64);
    let (stop, stop_rx) = watch::channel(false);
    let sched = tokio::spawn(scheduler::run(cfg, monitor, opts.host_name, opts.host, stats, tx, stop_rx));
    let mut sink = StdoutSink;
    loop {
        tokio::select! {
            p = rx.recv() => match p {
                Some(p) => sink.send(p),
                None => break,
            },
            _ = shutdown.changed() => {
                let _ = stop.send(true);
            }
        }
    }
    let _ = sched.await;
    Ok(())
}

fn make_sender(
    b: &Bootstrap,
    ep: &Endpoint,
    client: reqwest::Client,
    base: String,
    monitor: String,
    host_name: String,
) -> MakeSender {
    let b = b.clone();
    let ep = ep.clone();
    let host_id = machine_id_hash(b.host_root.as_deref(), &host_name);
    Box::new(move |cfg: &ServerConfig, shared: &Shared| {
        let timeout = cfg.transport.timeout.duration();
        match cfg.transport.mode {
            TransportMode::Native => {
                if ep == Endpoint::Standalone {
                    return Err("transport.mode native needs a Ket endpoint".into());
                }
                Ok(Sender::Native {
                    api: Api::new(client.clone(), base.clone(), shared.token(), timeout),
                    compression: cfg.compression,
                })
            }
            TransportMode::Otlp => {
                let node = NodeInfo {
                    monitor: monitor.clone(),
                    host_name: host_name.clone(),
                    host_id: Some(host_id.clone()),
                    labels: cfg.labels.clone(),
                };
                let token = shared.token();
                let ket = (ep != Endpoint::Standalone).then(|| KetTarget {
                    client: &client,
                    base: &base,
                    token: token.as_deref(),
                    local: !matches!(ep, Endpoint::Http(_)),
                });
                let external = || client::http_client(&b, &Endpoint::Http(String::new()));
                let ca = b.ca_file.as_ref().and_then(|p| std::fs::read(p).ok());
                OtlpSender::new(&cfg.transport.otlp, timeout, &node, ket, &external, ca)
                    .map(|s| Sender::Otlp(Box::new(s)))
            }
        }
    })
}

async fn collect_loop(
    mut cfg_rx: watch::Receiver<Arc<ServerConfig>>,
    monitor: String,
    host_name: String,
    host: Arc<dyn Host>,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Vec<Point>>,
    mut stop: watch::Receiver<bool>,
) {
    let mut cfg = cfg_rx.borrow_and_update().clone();
    loop {
        let view = collection_view(&cfg);
        let (sched_stop, sched_stop_rx) = watch::channel(false);
        let task = tokio::spawn(scheduler::run(
            (*cfg).clone(),
            monitor.clone(),
            host_name.clone(),
            host.clone(),
            stats.clone(),
            tx.clone(),
            sched_stop_rx,
        ));
        let next = loop {
            tokio::select! {
                r = cfg_rx.changed() => {
                    if r.is_err() {
                        break None;
                    }
                    let c = cfg_rx.borrow_and_update().clone();
                    if collection_view(&c) != view {
                        break Some(c);
                    }
                }
                _ = stop.changed() => break None,
            }
        };
        let _ = sched_stop.send(true);
        let _ = task.await;
        match next {
            Some(c) => cfg = c,
            None => return,
        }
    }
}

struct Control {
    b: Bootstrap,
    opts_dir: PathBuf,
    shared: Arc<Shared>,
    cfg_tx: watch::Sender<Arc<ServerConfig>>,
    monitor: String,
    host_name: String,
}

impl Control {
    fn hello_body(&self) -> Value {
        let (os, arch) = crate::platform();
        let available: Vec<&str> = crate::semconv::COLLECTORS.iter().map(|c| c.name).collect();
        // secrets in krm.toml stay on this machine
        let mut overrides = json!(self.b.overrides);
        crate::config::runtimes::mask_secrets(&mut overrides);
        json!({
            "name": self.monitor,
            "agent_version": crate::VERSION,
            "protocol_min": crate::PROTOCOL,
            "protocol_max": crate::PROTOCOL,
            "os": os,
            "arch": arch,
            "hostname": self.host_name,
            "machine_id_hash": machine_id_hash(self.b.host_root.as_deref(), &self.host_name),
            "boot_id": boot_id(self.b.host_root.as_deref()),
            "available": available,
            "overrides": overrides,
            "runtimes": crate::runtime::inventory(&self.shared.stats),
            "runtimes_total": self.shared.stats.runtimes_total.load(Ordering::Relaxed),
            "sent_at_ms": now_ms(),
        })
    }

    /// Re-reads the token (a rotated `token_file`, a saved enrollment token).
    fn refresh_token(&self, api: &mut Api) {
        self.shared.set_token(current_token(&self.b, &self.opts_dir));
        api.set_token(self.shared.token());
    }

    /// How long to wait after a failed call.
    fn pause(e: &ApiError, backoff: &mut Duration) -> Duration {
        let wait = match e.outcome() {
            Outcome::Unauthorized(_) => TOKEN_RECHECK,
            Outcome::Unsupported(_) => Duration::from_secs(600),
            Outcome::Retry(Some(after), _) => after,
            _ => *backoff,
        };
        *backoff = (*backoff * 2).min(Duration::from_secs(60));
        wait
    }

    async fn apply(&self, api: &Api, v: &ConfigVersion) {
        let (ok, error, report) = match resolve(&v.config, &self.b) {
            Ok((cfg, report)) => {
                *self.shared.config_version.lock().unwrap_or_else(|p| p.into_inner()) = v.id.clone();
                let _ = self.cfg_tx.send(Arc::new(cfg));
                (true, None, report)
            }
            Err(e) => {
                eprintln!("krm: config {} refused, keeping the last good one: {e}", v.id);
                (false, Some(e), overrides::OverridesReport::default())
            }
        };
        let mut body = json!({"version": v.id, "ok": ok, "overrides": report});
        if let Some(e) = error {
            body["error"] = Value::String(e.chars().take(2000).collect());
        }
        if let Err(e) = api.config_ack(&body).await {
            eprintln!("krm: config ack: {e}");
        }
    }

    async fn run(self, mut api: Api, wait_override: Option<u64>, status_tx: watch::Sender<u64>) {
        let mut backoff = Duration::from_secs(1);
        let hello = loop {
            self.refresh_token(&mut api);
            let sent = now_ms();
            match api.hello(&self.hello_body()).await {
                Ok(h) => {
                    let rtt = now_ms() - sent;
                    if h.server_time_ms > 0 {
                        let offset = h.server_time_ms - (sent + rtt / 2);
                        let applied = if offset.abs() >= MIN_SKEW_MS { offset } else { 0 };
                        self.shared.clock_offset_ms.store(applied, Ordering::Relaxed);
                    }
                    break h;
                }
                Err(e) => {
                    eprintln!("krm: hello: {}", crate::hint::with_fix(&e.to_string()));
                    tokio::time::sleep(Self::pause(&e, &mut backoff)).await;
                }
            }
        };
        if let Some(t) = &hello.token {
            let path = token_path(&self.b, &self.opts_dir);
            match save_token(&path, t) {
                Ok(()) => eprintln!("krm: enrolled as {}; token saved to {}", hello.name, path.display()),
                Err(e) => eprintln!("krm: enrolled, but the token could not be saved to {}: {e}", path.display()),
            }
            self.shared.set_token(Some(t.clone()));
            api.set_token(Some(t.clone()));
        }
        if hello.update_available
            && let Some(v) = &hello.latest_agent_version
        {
            eprintln!("krm: version {v} is available (this is {}); updates are manual", crate::VERSION);
        }
        let _ = status_tx.send(hello.status_interval_s.unwrap_or(STATUS_INTERVAL_S));
        self.shared.connected.store(true, Ordering::SeqCst);
        let mut have = None;
        if let Some(v) = &hello.config {
            self.apply(&api, v).await;
            have = Some(v.id.clone());
        }
        let wait = wait_override.or(hello.poll_wait_s).unwrap_or(POLL_WAIT_S);
        backoff = Duration::from_secs(1);
        loop {
            let timeout = self.cfg_tx.borrow().transport.timeout.duration();
            api.set_timeout(timeout);
            match api.config_poll(have.as_deref(), wait).await {
                Ok(Some(v)) => {
                    backoff = Duration::from_secs(1);
                    self.apply(&api, &v).await;
                    // a refused version is not asked for again; the next push replaces it
                    have = Some(v.id);
                }
                Ok(None) => backoff = Duration::from_secs(1),
                Err(e) => {
                    eprintln!("krm: config poll: {}", crate::hint::with_fix(&e.to_string()));
                    tokio::time::sleep(Self::pause(&e, &mut backoff)).await;
                    self.refresh_token(&mut api);
                }
            }
        }
    }
}

fn status_body(shared: &Shared) -> Value {
    let collectors: BTreeMap<&str, Value> = shared
        .stats
        .statuses()
        .into_iter()
        .map(|(n, s)| (n, json!({"state": s.state, "reason": s.reason, "interval_ms": s.interval_ms, "deadline_misses": s.deadline_misses})))
        .collect();
    let buf = shared.buffer.lock().unwrap_or_else(|p| p.into_inner()).clone();
    let mut inventory = json!(shared.inventory.lock().unwrap_or_else(|p| p.into_inner()).clone());
    inventory["checks"] = check_report(&scheduler::lock(&shared.stats.checks)).into();
    let transport = shared.transport.lock().unwrap_or_else(|p| p.into_inner()).clone();
    json!({
        "collectors": collectors,
        "buffer": {
            "bytes": buf.bytes,
            "batches": buf.batches,
            "oldest_age_s": buf.oldest_age_s,
            "dropped_batches": buf.dropped_batches,
            "dropped_points": buf.dropped_points,
        },
        "inventory": inventory,
        "runtimes": crate::runtime::inventory(&shared.stats),
        "runtimes_total": shared.stats.runtimes_total.load(Ordering::Relaxed),
        "clock_skew_ms": shared.clock_offset_ms.load(Ordering::Relaxed),
        "last_seq": shared.last_seq.load(Ordering::Relaxed),
        "transport": transport,
    })
}

/// What a status report is sent again for: collector states, checks that turned, the transport state, new drops, and the
/// runtimes found.
fn status_key(shared: &Shared) -> String {
    let states: Vec<(&str, &str)> = shared.stats.statuses().into_iter().map(|(n, s)| (n, s.state)).collect();
    let t = shared.transport.lock().unwrap_or_else(|p| p.into_inner()).state;
    let drops = shared.stats.dropped_batches.load(Ordering::Relaxed);
    let checks = scheduler::lock(&shared.stats.checks);
    let up: Vec<(&String, Option<bool>)> = checks.iter().map(|(n, c)| (n, c.up)).collect();
    // a runtime that starts or stops shows on the node page at once
    let runtimes = crate::runtime::inventory(&shared.stats);
    format!("{states:?}|{t}|{drops}|{up:?}|{runtimes:?}")
}

async fn status_loop(
    mut api: Api,
    shared: Arc<Shared>,
    mut interval_rx: watch::Receiver<u64>,
    interval_override: Option<Duration>,
    b: Bootstrap,
    dir: PathBuf,
) {
    let mut last_sent: Option<tokio::time::Instant> = None;
    let mut last_key = String::new();
    loop {
        tokio::select! {
            _ = tokio::time::sleep(STATUS_CHECK.min(interval_override.unwrap_or(STATUS_CHECK))) => {}
            r = interval_rx.changed() => if r.is_err() { return },
        }
        if !shared.connected.load(Ordering::SeqCst) {
            continue;
        }
        let every = interval_override.unwrap_or_else(|| Duration::from_secs(*interval_rx.borrow()));
        let key = status_key(&shared);
        let due = last_sent.is_none_or(|t| t.elapsed() >= every) || key != last_key;
        if !due {
            continue;
        }
        api.set_token(current_token(&b, &dir).or_else(|| shared.token()));
        match api.status(&status_body(&shared)).await {
            Ok(()) => {
                last_key = key;
                last_sent = Some(tokio::time::Instant::now());
            }
            Err(e) => eprintln!("krm: status: {e}"),
        }
    }
}

/// `krm config print --effective` with a Ket endpoint: the monitor's current config from Ket (no wait), with the
/// local overrides applied.
pub async fn fetch_config(b: &Bootstrap) -> Result<(ServerConfig, overrides::OverridesReport), String> {
    let ep = b.endpoint()?;
    let dir = b.buffer_dir.clone().unwrap_or_else(crate::buffer::default_dir);
    let api =
        Api::new(client::http_client(b, &ep)?, client::base_url(&ep), current_token(b, &dir), Duration::from_secs(10));
    match api.config_poll(None, 0).await.map_err(|e| format!("config from Ket: {e}"))? {
        Some(v) => resolve(&v.config, b),
        None => Err("Ket has no config for this monitor yet".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn collection_view_ignores_transport_and_buffer() {
        let a = ServerConfig::default();
        let mut b = a.clone();
        b.buffer.max_bytes = 1;
        b.transport.mode = TransportMode::Otlp;
        b.max_batch_series = 3;
        assert_eq!(collection_view(&a), collection_view(&b));
        b.flush_interval = crate::config::Dur::secs(20);
        assert_ne!(collection_view(&a), collection_view(&b));
    }

    #[test]
    fn tokens_prefer_a_saved_enrollment_token() {
        let dir = std::env::temp_dir().join(format!("krm-tok-{}", crate::proto::random_u64()));
        let buf = dir.join("buffer");
        let b = Bootstrap { token: Some("ket_krm_enrollment_key_x".into()), ..Default::default() };
        assert_eq!(current_token(&b, &buf).as_deref(), Some("ket_krm_enrollment_key_x"));
        save_token(&token_path(&b, &buf), "ket_krm_monitor_token_y").unwrap();
        assert_eq!(current_token(&b, &buf).as_deref(), Some("ket_krm_monitor_token_y"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(token_path(&b, &buf)).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        let f = Bootstrap { token_file: Some(dir.join("tf")), ..Default::default() };
        save_token(&token_path(&f, &buf), "ket_krm_from_file_z").unwrap();
        assert_eq!(current_token(&f, &buf).as_deref(), Some("ket_krm_from_file_z"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn machine_ids_are_hashed() {
        let h = machine_id_hash(Some(Path::new("definitely/not/a/root")), "web-1");
        assert_eq!(h.len(), 16);
        assert_eq!(h, machine_id_hash(Some(Path::new("definitely/not/a/root")), "web-1"));
        assert_ne!(h, machine_id_hash(Some(Path::new("definitely/not/a/root")), "web-2"));
    }
}
