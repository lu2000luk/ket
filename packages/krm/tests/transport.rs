//! Transport and buffer against fakes (26 §8, §20): the agent loop end to end (enrollment, hello, live config apply
//! and ack, status, native ingest), every ingest response path, dedupe, OTLP over HTTP protobuf, HTTP JSON and gRPC,
//! the local socket or pipe, and the outage resend under each drop policy.

mod fake;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use fake::{FakeCollector, FakeKet, Req, Resp, Script, serve_tcp, wait_for};
use krm::agent::{self, Options};
use krm::buffer::Buffer;
use krm::collect::host::{MemStat, RecordedHost, Snapshot};
use krm::collect::selfmon::Stats;
use krm::config::server::BufferPolicy;
use krm::config::{Bootstrap, Endpoint, ServerConfig};
use krm::semconv::Kind;
use krm::series::{Point, SeriesDef};
use krm::transport::client::{self, Api};
use krm::transport::otlp::{NodeInfo, OtlpSender};
use krm::transport::{MakeSender, Outcome, Sender, Shared, Shipper};
use opentelemetry_proto::tonic::logs::v1::{LogRecord, ResourceLogs, ScopeLogs};
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("krm-tr-{name}-{}", krm::proto::random_u64()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn cfg(v: Value) -> ServerConfig {
    let c: ServerConfig = serde_json::from_value(v).unwrap();
    assert!(c.validate().is_empty(), "{:?}", c.validate());
    c
}

fn point(i: u64) -> Point {
    let s = SeriesDef::new(
        "system.memory.usage",
        Kind::Gauge,
        "By",
        vec![("i".into(), i.to_string()), ("monitor".into(), "m".into())],
    );
    Point::raw(Arc::new(s), 1_700_000_000_000 + i as i64, i as f64)
}

/// A shipper sending natively to `base` with `token`; `max_batch_series: 1` makes every send its own batch.
struct Harness {
    tx: Option<mpsc::Sender<Vec<Point>>>,
    cfg_tx: watch::Sender<Arc<ServerConfig>>,
    shared: Arc<Shared>,
    task: tokio::task::JoinHandle<Buffer>,
    dir: PathBuf,
}

impl Harness {
    fn native(name: &str, base: String, c: ServerConfig) -> Self {
        let client = client::http_client(&Bootstrap::default(), &Endpoint::Http(base.clone())).unwrap();
        let make: MakeSender = Box::new(move |cfg: &ServerConfig, shared: &Shared| {
            Ok(Sender::Native {
                api: Api::new(client.clone(), base.clone(), shared.token(), cfg.transport.timeout.duration()),
                compression: cfg.compression,
            })
        });
        Self::with(name, make, c)
    }

    fn with(name: &str, make: MakeSender, c: ServerConfig) -> Self {
        let dir = tmp(name);
        let shared = Arc::new(Shared::new(Arc::new(Stats::default())));
        shared.set_token(Some("ket_krm_good".into()));
        shared.connected.store(true, Ordering::SeqCst);
        let (buffer, _) = Buffer::open(&dir, c.buffer.clone()).unwrap();
        let c = Arc::new(c);
        let (cfg_tx, cfg_rx) = watch::channel(c.clone());
        let (tx, rx) = mpsc::channel(1);
        let task = tokio::spawn(Shipper::new(buffer, make, shared.clone(), c).run(rx, cfg_rx));
        Self { tx: Some(tx), cfg_tx, shared, task, dir }
    }

    async fn send(&self, i: u64) {
        self.tx.as_ref().unwrap().send(vec![point(i)]).await.unwrap();
    }

    async fn finish(mut self) -> Buffer {
        self.tx = None;
        let b = self.task.await.unwrap();
        let _ = std::fs::remove_dir_all(&self.dir);
        b
    }
}

fn quick() -> Value {
    json!({"flush_interval": "1s", "max_batch_series": 1, "buffer": {"resend_rate": 1000.0}})
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retry_after_backoff_and_strict_order() {
    let ket = FakeKet::new();
    ket.st().script.extend([Script::Retry(429, 1), Script::Retry(503, 1)]);
    let base = format!("http://{}", ket.serve().await);
    let h = Harness::native("retry", base, cfg(quick()));
    for i in 1..=4 {
        h.send(i).await;
    }
    wait_for(15, "four batches", || ket.st().accepted.len() == 4).await;
    assert_eq!(ket.accepted_seqs(), vec![1, 2, 3, 4], "buffered batches resend in seq order");
    {
        let st = ket.st();
        let first: Vec<u64> = st.attempts.iter().take(3).map(|r| r.batch.seq).collect();
        assert_eq!(first, vec![1, 1, 1], "seq 1 retried after 429 and 503; nothing overtook it");
        let r = &st.attempts[0];
        assert_eq!(r.auth.as_deref(), Some("Bearer ket_krm_good"));
        assert!(r.agent.as_deref().unwrap().starts_with(krm::VERSION));
        assert_eq!(r.encoding.as_deref(), Some("zstd"));
        assert_eq!(r.batch.defs.len(), 1);
        assert_eq!(r.batch.batch_id.len(), 16);
    }
    assert_eq!(h.shared.stats.send_errors.load(Ordering::Relaxed), 2);
    let b = h.finish().await;
    assert!(b.is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn shipper_applies_a_new_config_live() {
    let ket = FakeKet::new();
    let base = format!("http://{}", ket.serve().await);
    let h = Harness::native("live", base, cfg(quick()));
    h.send(1).await;
    wait_for(5, "a zstd batch", || ket.st().accepted.len() == 1).await;
    let mut gz = quick();
    gz["compression"] = json!("gzip");
    h.cfg_tx.send(Arc::new(cfg(gz))).unwrap();
    tokio::time::sleep(Duration::from_millis(100)).await;
    h.send(2).await;
    wait_for(5, "a gzip batch", || ket.st().accepted.len() == 2).await;
    let enc: Vec<Option<String>> = ket.st().accepted.iter().map(|r| r.encoding.clone()).collect();
    assert_eq!(enc, vec![Some("zstd".into()), Some("gzip".into())]);
    h.finish().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unauthorized_stops_until_the_token_changes() {
    let ket = FakeKet::new();
    ket.st().tokens = vec!["ket_krm_new".into()];
    let base = format!("http://{}", ket.serve().await);
    let h = Harness::native("401", base, cfg(quick()));
    h.send(1).await;
    wait_for(5, "the 401", || ket.st().attempts.len() == 1).await;
    for i in 2..=3 {
        h.send(i).await;
    }
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(ket.st().attempts.len(), 1, "no sends while the token is refused");
    assert_eq!(h.shared.transport.lock().unwrap().state, "unauthorized");
    h.shared.set_token(Some("ket_krm_new".into()));
    wait_for(10, "resume", || ket.st().accepted.len() == 3).await;
    assert_eq!(ket.accepted_seqs(), vec![1, 2, 3]);
    assert_eq!(ket.st().accepted[0].auth.as_deref(), Some("Bearer ket_krm_new"));
    h.finish().await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn too_large_halves_and_drops_rejected() {
    let ket = FakeKet::new();
    ket.st().max_points = Some(1);
    let base = format!("http://{}", ket.serve().await);
    // batches of 4 series
    let h = Harness::native("413", base, cfg(json!({"flush_interval": "1s", "max_batch_series": 4})));
    h.tx.as_ref().unwrap().send((1..=4).map(point).collect()).await.unwrap();
    wait_for(10, "four halves", || ket.st().accepted.len() == 4).await;
    {
        let st = ket.st();
        let mut parts: Vec<u32> = st.accepted.iter().map(|r| r.batch.part).collect();
        parts.sort_unstable();
        assert_eq!(parts, vec![4, 5, 6, 7], "quarters of the whole (h = 1)");
        assert!(st.accepted.iter().all(|r| r.batch.seq == 1 && r.batch.batch_id == st.accepted[0].batch.batch_id));
        assert!(st.accepted.iter().all(|r| r.batch.defs.len() == 1));
    }
    // limits halved: the next sends go out as smaller batches; a 400 drops one and the next goes on
    ket.st().max_points = None;
    ket.st().script.push_back(Script::Status(400));
    h.tx.as_ref().unwrap().send(vec![point(5)]).await.unwrap();
    h.tx.as_ref().unwrap().send(vec![point(6)]).await.unwrap();
    wait_for(10, "batch after the 400", || ket.st().accepted.len() == 5).await;
    assert_eq!(h.shared.stats.send_errors.load(Ordering::Relaxed), 1);
    let b = h.finish().await;
    assert!(b.is_empty(), "a refused batch is not kept");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn protocol_unsupported_stops_sending() {
    let ket = FakeKet::new();
    ket.st().script.push_back(Script::Status(426));
    let base = format!("http://{}", ket.serve().await);
    let h = Harness::native("426", base, cfg(quick()));
    h.send(1).await;
    wait_for(5, "the 426", || ket.st().attempts.len() == 1).await;
    h.send(2).await;
    tokio::time::sleep(Duration::from_millis(1200)).await;
    assert_eq!(ket.st().attempts.len(), 1);
    assert_eq!(h.shared.transport.lock().unwrap().state, "protocol_unsupported");
    let b = h.finish().await;
    assert_eq!(b.len(), 2, "both batches wait in the buffer");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn resent_batches_are_deduped() {
    let ket = FakeKet::new();
    ket.st().script.push_back(Script::AcceptThen503);
    let base = format!("http://{}", ket.serve().await);
    let h = Harness::native("dedupe", base, cfg(quick()));
    h.send(1).await;
    h.send(2).await;
    wait_for(10, "both batches", || ket.st().accepted.len() == 2).await;
    {
        let st = ket.st();
        assert_eq!(st.duplicates, 1, "the resend of seq 1 was a duplicate");
        assert_eq!(st.attempts[0].batch.batch_id, st.attempts[1].batch.batch_id, "a resend keeps its batch id");
        assert_eq!(st.accepted.iter().map(|r| r.batch.seq).collect::<Vec<_>>(), vec![1, 2]);
    }
    assert_eq!(h.shared.stats.duplicates.load(Ordering::Relaxed), 1);
    h.finish().await;
}

/// An outage, then in-order resend, with the buffer cap hit under each drop policy.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage_resend_under_each_drop_policy() {
    for policy in ["drop_oldest", "drop_newest", "block"] {
        let ket = FakeKet::new();
        ket.st().down = true;
        let base = format!("http://{}", ket.serve().await);
        // records are ~150 bytes: about three fit
        let c = cfg(json!({"flush_interval": "1s", "max_batch_series": 1,
            "buffer": {"resend_rate": 1000.0, "max_bytes": 520, "segment_bytes": 200, "policy": policy}}));
        let h = Harness::native(policy, base, c);
        let tx = h.tx.clone().unwrap();
        let feeder = tokio::spawn(async move {
            for i in 1..=6 {
                tx.send(vec![point(i)]).await.unwrap();
            }
        });
        if policy == "block" {
            tokio::time::sleep(Duration::from_millis(800)).await;
            assert!(!feeder.is_finished(), "block pauses collection while the buffer is full");
        } else {
            feeder.await.unwrap();
            tokio::time::sleep(Duration::from_millis(300)).await;
        }
        ket.st().down = false;
        let stats = h.shared.stats.clone();
        let settled = || ket.accepted_seqs().len() as u64 + stats.dropped_batches.load(Ordering::Relaxed) == 6;
        wait_for(15, policy, settled).await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        let seqs = ket.accepted_seqs();
        assert!(seqs.windows(2).all(|w| w[0] < w[1]), "{policy}: in order: {seqs:?}");
        let dropped = h.shared.stats.dropped_batches.load(Ordering::Relaxed);
        match policy {
            "drop_oldest" => {
                assert!(dropped > 0 && !seqs.contains(&1) && seqs.contains(&6), "{policy}: {seqs:?}");
            }
            "drop_newest" => {
                assert!(dropped > 0 && seqs.contains(&1) && !seqs.contains(&6), "{policy}: {seqs:?}");
            }
            _ => assert_eq!((dropped, seqs.clone()), (0, vec![1, 2, 3, 4, 5, 6]), "block never drops"),
        }
        assert_eq!(seqs.len() as u64 + dropped, 6, "{policy}: every batch is delivered or counted");
        let b = h.finish().await;
        assert!(b.is_empty());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn otlp_http_protobuf_json_and_grpc() {
    for protocol in ["http/protobuf", "http/json", "grpc"] {
        let col = FakeCollector::default();
        let addr = if protocol == "grpc" { col.serve_grpc().await } else { col.serve_http().await };
        let c = cfg(json!({"flush_interval": "1s", "max_batch_series": 1, "labels": {"dc": "fra1"},
            "transport": {"mode": "otlp", "otlp": {"endpoint": format!("http://{addr}"), "protocol": protocol,
                "headers": {"x-api-key": "k1"}}}}));
        let make: MakeSender = Box::new(|cfg: &ServerConfig, _shared: &Shared| {
            let node = NodeInfo {
                monitor: "m".into(),
                host_name: "h".into(),
                host_id: Some("id".into()),
                labels: cfg.labels.clone(),
            };
            let ext = || client::http_client(&Bootstrap::default(), &Endpoint::Http(String::new()));
            OtlpSender::new(&cfg.transport.otlp, cfg.transport.timeout.duration(), &node, None, &ext, None)
                .map(|s| Sender::Otlp(Box::new(s)))
        });
        let h = Harness::with(&format!("otlp-{}", protocol.replace('/', "-")), make, c);
        h.send(1).await;
        wait_for(10, protocol, || !col.state.lock().unwrap().metrics.is_empty()).await;
        {
            let st = col.state.lock().unwrap();
            let (ct, headers, req) = &st.metrics[0];
            let expected = match protocol {
                "http/protobuf" => "application/x-protobuf",
                "http/json" => "application/json",
                _ => "grpc",
            };
            assert_eq!(ct, expected);
            assert_eq!(headers.get("x-api-key").map(String::as_str), Some("k1"), "{protocol}");
            let rm = &req.resource_metrics[0];
            let keys: Vec<&str> = rm.resource.as_ref().unwrap().attributes.iter().map(|a| a.key.as_str()).collect();
            assert!(
                keys.contains(&"ket.krm.monitor") && keys.contains(&"dc") && keys.contains(&"service.name"),
                "{keys:?}"
            );
            assert_eq!(rm.scope_metrics[0].metrics[0].name, "system.memory.usage");
        }
        h.finish().await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_otlp_retry_leaves_out_what_was_accepted() {
    // logs: 503, 413, then fine
    let seen = Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let log = seen.clone();
    let addr = serve_tcp(Arc::new(move |req: Req| {
        let log = log.clone();
        Box::pin(async move {
            let mut l = log.lock().unwrap();
            l.push(req.path.clone());
            let n = l.iter().filter(|p| *p == "/v1/logs").count();
            match (req.path.as_str(), n) {
                ("/v1/logs", 1) => Resp::empty(503),
                ("/v1/logs", 2) => Resp::empty(413),
                _ => Resp::json(200, json!({})),
            }
        })
    }))
    .await;
    let c = cfg(json!({"transport": {"mode": "otlp", "otlp": {"endpoint": format!("http://{addr}")}}}));
    let node = NodeInfo { monitor: "m".into(), host_name: "h".into(), host_id: None, labels: Default::default() };
    let ext = || client::http_client(&Bootstrap::default(), &Endpoint::Http(String::new()));
    let mut s = OtlpSender::new(&c.transport.otlp, Duration::from_secs(5), &node, None, &ext, None).unwrap();
    let mut batch = krm::proto::build_batch(1, [7; 16], 0, "", &[point(1), point(2)], 0);
    let scope = ScopeLogs { log_records: vec![LogRecord::default()], ..Default::default() };
    batch.logs = vec![ResourceLogs { scope_logs: vec![scope], ..Default::default() }; 2];

    assert!(matches!(s.send(&batch).await, Outcome::Retry(..)));
    assert!(matches!(s.send(&batch).await, Outcome::TooLarge));
    let (a, b) = batch.halves().unwrap();
    for part in [&a, &b, &a] {
        assert!(matches!(s.send(part).await, Outcome::Ok { .. }));
    }
    let paths = |p: &str| seen.lock().unwrap().iter().filter(|x| *x == p).count();
    assert_eq!((paths("/v1/metrics"), paths("/v1/logs")), (1, 4));
    batch.batch_id = vec![8; 16];
    assert!(matches!(s.send(&batch).await, Outcome::Ok { .. }));
    assert_eq!((paths("/v1/metrics"), paths("/v1/logs")), (2, 5));
}

fn recorded_host() -> Arc<RecordedHost> {
    Arc::new(RecordedHost::new(vec![Snapshot {
        memory: Some(MemStat { total: 1000, free: 400, available: Some(500), ..Default::default() }),
        ..Default::default()
    }]))
}

/// Only the memory collector, every second.
fn agent_config(extra: Value) -> Value {
    let mut c = json!({"flush_interval": "1s", "collectors": {
        "cpu": {"enabled": false}, "disk": {"enabled": false}, "network": {"enabled": false},
        "uptime": {"enabled": false}, "temperature": {"enabled": false}, "fds": {"enabled": false},
        "self": {"enabled": false}, "memory": {"interval": "1s"}}});
    if let (Some(o), Some(e)) = (c.as_object_mut(), extra.as_object()) {
        o.extend(e.clone());
    }
    c
}

fn options(dir: &std::path::Path) -> Options {
    Options {
        host: recorded_host(),
        host_name: "host-a".into(),
        buffer_dir: dir.join("buffer"),
        poll_wait_s: Some(1),
        status_interval: Some(Duration::from_millis(500)),
    }
}

/// Enrollment, hello, config applied live and acked (a bad one refused), status reports, native ingest.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn agent_end_to_end_with_live_config() {
    let ket = FakeKet::new();
    {
        let mut st = ket.st();
        st.enroll = Some(("ket_krm_enroll_key_0001".into(), "ket_krm_monitor_token_01".into()));
        st.tokens = vec!["ket_krm_monitor_token_01".into()];
        st.config = Some(("krv_1".into(), agent_config(json!({}))));
    }
    let addr = ket.serve().await;
    let dir = tmp("agent");
    let b = Bootstrap {
        name: Some("web-1".into()),
        endpoint: Some(format!("http://{addr}")),
        allow_insecure: true,
        token: Some("ket_krm_enroll_key_0001".into()),
        overrides: [("max_series".to_string(), json!(500)), ("flush_interval".to_string(), json!("2s"))].into(),
        ..Default::default()
    };
    let (stop, shutdown) = watch::channel(false);
    let run = tokio::spawn(agent::run(b, options(&dir), shutdown));

    wait_for(10, "a batch with krv_1", || ket.st().accepted.iter().any(|r| r.batch.config_version == "krv_1")).await;
    {
        let st = ket.st();
        let (auth, hello) = &st.hellos[0];
        assert_eq!(auth.as_deref(), Some("Bearer ket_krm_enroll_key_0001"));
        assert_eq!(hello["name"], "web-1");
        assert_eq!(hello["protocol_max"], 1);
        assert_eq!(hello["overrides"]["max_series"], 500);
        let r = st.accepted.iter().find(|r| r.batch.config_version == "krv_1").unwrap();
        assert_eq!(r.auth.as_deref(), Some("Bearer ket_krm_monitor_token_01"), "the enrolled token replaces the key");
        assert!(r.batch.defs.iter().any(|d| d.name == "system.memory.usage"));
        let labels: Vec<(&str, &str)> =
            r.batch.defs[0].labels.iter().map(|l| (l.key.as_str(), l.value.as_str())).collect();
        assert!(labels.contains(&("monitor", "web-1")) && labels.contains(&("host.name", "host-a")), "{labels:?}");
        let ack = &st.acks[0];
        assert_eq!((ack["version"].as_str(), ack["ok"].as_bool()), (Some("krv_1"), Some(true)));
        assert_eq!(ack["overrides"]["applied"], json!(["max_series"]));
        assert_eq!(ack["overrides"]["ignored"][0]["reason"], "server_set", "the server set flush_interval");
    }
    assert_eq!(std::fs::read_to_string(dir.join("token")).unwrap().trim(), "ket_krm_monitor_token_01");

    // a new version arrives through the long poll and applies without a restart
    ket.set_config("krv_2", agent_config(json!({"labels": {"dc": "fra1"}, "compression": "gzip"})));
    // points the old collectors took just before the swap may still go out; wait for the new labels
    let has_dc = |r: &fake::Received| r.batch.defs[0].labels.iter().any(|l| l.key == "dc" && l.value == "fra1");
    wait_for(10, "a batch with krv_2", || {
        ket.st().accepted.iter().any(|r| r.batch.config_version == "krv_2" && has_dc(r))
    })
    .await;
    {
        let st = ket.st();
        assert!(st.acks.iter().any(|a| a["version"] == "krv_2" && a["ok"] == true));
        let r = st.accepted.iter().rev().find(|r| r.batch.config_version == "krv_2").unwrap();
        assert_eq!(r.encoding.as_deref(), Some("gzip"));
        assert!(st.accepted.iter().filter(|r| r.batch.config_version == "krv_1").all(|r| !has_dc(r)));
        assert_eq!(st.hellos.len(), 1, "one process, one hello");
    }

    // an invalid version is refused and acked as such; the last good one keeps running
    ket.set_config("krv_3", json!({"flush_interval": "1h"}));
    wait_for(10, "the refusal", || ket.st().acks.iter().any(|a| a["version"] == "krv_3")).await;
    {
        let st = ket.st();
        let a = st.acks.iter().find(|a| a["version"] == "krv_3").unwrap();
        assert_eq!(a["ok"], false);
        assert!(a["error"].as_str().unwrap().contains("flush_interval"));
    }
    let n = ket.st().accepted.len();
    wait_for(10, "batches after the refusal", || ket.st().accepted.len() > n + 1).await;
    assert_eq!(ket.st().accepted.last().unwrap().batch.config_version, "krv_2");

    wait_for(10, "a status report", || !ket.st().statuses.is_empty()).await;
    {
        let st = ket.st();
        let s = st.statuses.last().unwrap();
        assert_eq!(s["collectors"]["memory"]["state"], "ok");
        assert_eq!(s["transport"]["state"], "ok");
        assert_eq!(s["transport"]["mode"], "native");
        assert!(s["last_seq"].as_u64().unwrap() >= 1);
    }
    let seqs = ket.accepted_seqs();
    assert_eq!(seqs, (1..=seqs.len() as u64).collect::<Vec<_>>(), "seq is gap-free");

    stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(10), run).await.expect("the agent stops").unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

/// The local install: the same routes over a named pipe (Windows) or a Unix socket, with no token.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_endpoint_without_token() {
    let ket = FakeKet::new();
    ket.st().config = Some(("krv_1".into(), agent_config(json!({}))));
    let dir = tmp("local");
    std::fs::create_dir_all(&dir).unwrap();
    #[cfg(windows)]
    let endpoint = {
        let name = format!("krm-test-{}", krm::proto::random_u64());
        fake::serve_pipe(&name, ket.handler()).await;
        format!("pipe://{name}")
    };
    #[cfg(unix)]
    let endpoint = {
        let path = dir.join("krm.sock");
        fake::serve_unix(&path, ket.handler()).await;
        format!("unix://{}", path.display())
    };
    let b = Bootstrap { name: Some("ket@node1".into()), endpoint: Some(endpoint), ..Default::default() };
    assert!(b.validate().is_empty(), "{:?}", b.validate());
    let (stop, shutdown) = watch::channel(false);
    let run = tokio::spawn(agent::run(b, options(&dir), shutdown));
    wait_for(10, "a batch over the local endpoint", || !ket.st().accepted.is_empty()).await;
    assert_eq!(ket.st().accepted[0].auth, None, "no token on the local endpoint");
    assert_eq!(ket.st().hellos[0].1["name"], "ket@node1");
    stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(10), run).await.unwrap().unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

/// Points collected while Ket is unreachable at startup are buffered and arrive in order once it is up; a restart
/// continues the seq.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restart_resends_the_buffer_and_continues_seq() {
    let ket = FakeKet::new();
    ket.st().config = Some(("krv_1".into(), agent_config(json!({}))));
    ket.st().down = true;
    let addr = ket.serve().await;
    let dir = tmp("restart");
    let b = Bootstrap {
        name: Some("web-2".into()),
        endpoint: Some(format!("http://{addr}")),
        allow_insecure: true,
        token: Some("ket_krm_monitor_token_02".into()),
        ..Default::default()
    };
    let (stop, shutdown) = watch::channel(false);
    let run = tokio::spawn(agent::run(b.clone(), options(&dir), shutdown));
    wait_for(10, "failed sends", || ket.st().attempts.len() >= 2).await;
    stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(10), run).await.unwrap().unwrap().unwrap();
    let (buf, _) = Buffer::open(&dir.join("buffer"), Default::default()).unwrap();
    let kept = buf.len();
    let last = buf.last_seq();
    assert!(kept >= 2, "the outage's batches are on disk");
    drop(buf);

    ket.st().down = false;
    let (stop, shutdown) = watch::channel(false);
    let run = tokio::spawn(agent::run(b, options(&dir), shutdown));
    wait_for(15, "the buffered batches and a new one", || ket.accepted_seqs().last().is_some_and(|s| *s > last)).await;
    stop.send(true).unwrap();
    tokio::time::timeout(Duration::from_secs(10), run).await.unwrap().unwrap().unwrap();
    let seqs = ket.accepted_seqs();
    assert_eq!(&seqs[..kept], &(1..=kept as u64).collect::<Vec<_>>()[..], "{seqs:?}");
    assert!(seqs.windows(2).all(|w| w[0] < w[1]), "{seqs:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn drop_policy_names_match_the_config() {
    let c = cfg(json!({"buffer": {"policy": "block"}}));
    assert_eq!(c.buffer.policy, BufferPolicy::Block);
}
