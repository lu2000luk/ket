//! Fakes for the transport suites (26 §20): a fake Ket agent API and a fake OTLP collector (HTTP and gRPC), served by
//! hyper and tonic on loopback port 0, a Unix socket or a named pipe.
#![allow(dead_code)]

use std::collections::{HashMap, HashSet, VecDeque};
use std::convert::Infallible;
use std::future::Future;
use std::io::Read;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use http_body_util::{BodyExt, Full};
use hyper::body::{Bytes, Incoming};
use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use krm::proto::Batch;
use opentelemetry_proto::tonic::collector::metrics::v1::metrics_service_server::{
    MetricsService, MetricsServiceServer,
};
use opentelemetry_proto::tonic::collector::metrics::v1::{ExportMetricsServiceRequest, ExportMetricsServiceResponse};
use prost::Message;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite};

#[derive(Debug, Clone)]
pub struct Req {
    pub method: String,
    pub path: String,
    pub query: HashMap<String, String>,
    pub headers: HashMap<String, String>,
    pub body: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct Resp {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: Vec<u8>,
}

impl Resp {
    pub fn json(status: u16, v: Value) -> Self {
        Self {
            status,
            headers: vec![("content-type".into(), "application/json".into())],
            body: v.to_string().into_bytes(),
        }
    }

    pub fn empty(status: u16) -> Self {
        Self { status, headers: vec![], body: vec![] }
    }

    pub fn retry(status: u16, after: u64) -> Self {
        Self {
            status,
            headers: vec![("retry-after".into(), after.to_string())],
            body: b"{\"title\":\"busy\"}".to_vec(),
        }
    }
}

pub type Handler = Arc<dyn Fn(Req) -> Pin<Box<dyn Future<Output = Resp> + Send>> + Send + Sync>;

fn query(q: Option<&str>) -> HashMap<String, String> {
    q.unwrap_or("")
        .split('&')
        .filter_map(|kv| kv.split_once('='))
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect()
}

pub fn serve_conn<IO: AsyncRead + AsyncWrite + Unpin + Send + 'static>(io: IO, h: Handler) {
    let svc = service_fn(move |req: hyper::Request<Incoming>| {
        let h = h.clone();
        async move {
            let (parts, body) = req.into_parts();
            let body = body.collect().await.map(|c| c.to_bytes().to_vec()).unwrap_or_default();
            let headers = parts
                .headers
                .iter()
                .map(|(k, v)| (k.as_str().to_string(), v.to_str().unwrap_or("").to_string()))
                .collect();
            let r = h(Req {
                method: parts.method.to_string(),
                path: parts.uri.path().to_string(),
                query: query(parts.uri.query()),
                headers,
                body,
            })
            .await;
            let mut b = hyper::Response::builder().status(r.status);
            for (k, v) in r.headers {
                b = b.header(k, v);
            }
            Ok::<_, Infallible>(b.body(Full::new(Bytes::from(r.body))).expect("response"))
        }
    });
    tokio::spawn(http1::Builder::new().serve_connection(TokioIo::new(io), svc));
}

pub async fn serve_tcp(h: Handler) -> SocketAddr {
    let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((s, _)) = l.accept().await {
            serve_conn(s, h.clone());
        }
    });
    addr
}

#[cfg(unix)]
pub async fn serve_unix(path: &std::path::Path, h: Handler) {
    let _ = std::fs::remove_file(path);
    let l = tokio::net::UnixListener::bind(path).unwrap();
    tokio::spawn(async move {
        while let Ok((s, _)) = l.accept().await {
            serve_conn(s, h.clone());
        }
    });
}

#[cfg(windows)]
pub async fn serve_pipe(name: &str, h: Handler) {
    use tokio::net::windows::named_pipe::ServerOptions;
    let full = format!(r"\\.\pipe\{name}");
    let mut server = ServerOptions::new().first_pipe_instance(true).create(&full).unwrap();
    tokio::spawn(async move {
        loop {
            if server.connect().await.is_err() {
                return;
            }
            let next = ServerOptions::new().create(&full).unwrap();
            let connected = std::mem::replace(&mut server, next);
            serve_conn(connected, h.clone());
        }
    });
}

/// Polls `f` every 20 ms until it holds or `secs` pass.
pub async fn wait_for(secs: u64, what: &str, mut f: impl FnMut() -> bool) {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    while !f() {
        assert!(tokio::time::Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Fake Ket agent API

/// A scripted ingest answer.
#[derive(Debug, Clone)]
pub enum Script {
    Status(u16),
    /// 429/503 with `Retry-After: n`.
    Retry(u16, u64),
    /// Store the batch, then answer 503 (the answer was lost: the agent resends and the server dedupes).
    AcceptThen503,
}

#[derive(Debug, Clone)]
pub struct Received {
    pub auth: Option<String>,
    pub agent: Option<String>,
    pub encoding: Option<String>,
    pub batch: Batch,
}

#[derive(Debug, Default)]
pub struct KetState {
    /// Every ingest call, decoded.
    pub attempts: Vec<Received>,
    /// Accepted batches (deduped on batch_id and part).
    pub accepted: Vec<Received>,
    pub duplicates: usize,
    pub seen: HashSet<(Vec<u8>, u32)>,
    pub script: VecDeque<Script>,
    /// While set, ingest answers 503 with `Retry-After: 1`.
    pub down: bool,
    /// Batches with more points than this get 413.
    pub max_points: Option<usize>,
    /// Bearer tokens ingest and the config routes accept (any when empty).
    pub tokens: Vec<String>,
    /// Enrollment: (key, monitor token) the hello exchanges.
    pub enroll: Option<(String, String)>,
    pub hellos: Vec<(Option<String>, Value)>,
    pub acks: Vec<Value>,
    pub statuses: Vec<Value>,
    pub polls: usize,
    pub config: Option<(String, Value)>,
}

#[derive(Clone)]
pub struct FakeKet {
    pub state: Arc<Mutex<KetState>>,
}

fn decode_body(encoding: Option<&str>, body: &[u8]) -> Vec<u8> {
    match encoding {
        Some("zstd") => zstd::bulk::decompress(body, 64 << 20).unwrap(),
        Some("gzip") => {
            let mut out = Vec::new();
            flate2::read::GzDecoder::new(body).read_to_end(&mut out).unwrap();
            out
        }
        _ => body.to_vec(),
    }
}

impl FakeKet {
    pub fn new() -> Self {
        Self { state: Arc::new(Mutex::new(KetState::default())) }
    }

    pub fn st(&self) -> std::sync::MutexGuard<'_, KetState> {
        self.state.lock().unwrap()
    }

    pub fn set_config(&self, id: &str, cfg: Value) {
        self.st().config = Some((id.to_string(), cfg));
    }

    pub fn handler(&self) -> Handler {
        let state = self.state.clone();
        Arc::new(move |req: Req| {
            let state = state.clone();
            Box::pin(async move { handle(state, req).await })
        })
    }

    pub async fn serve(&self) -> SocketAddr {
        serve_tcp(self.handler()).await
    }

    pub fn accepted_seqs(&self) -> Vec<u64> {
        self.st().accepted.iter().map(|r| r.batch.seq).collect()
    }
}

fn config_json(id: &str, cfg: &Value) -> Value {
    json!({"id": id, "version": 1, "sha256": "00", "config": cfg})
}

async fn handle(state: Arc<Mutex<KetState>>, req: Req) -> Resp {
    let auth = req.headers.get("authorization").cloned();
    let token = auth.as_deref().and_then(|a| a.strip_prefix("Bearer ")).map(str::to_string);
    let allowed = |st: &KetState| st.tokens.is_empty() || token.as_ref().is_some_and(|t| st.tokens.contains(t));
    match (req.method.as_str(), req.path.as_str()) {
        ("POST", "/krm/v1/hello") => {
            let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
            let mut st = state.lock().unwrap();
            st.hellos.push((auth.clone(), body));
            let mut minted = None;
            if let (Some((key, tok)), Some(t)) = (st.enroll.clone(), token.as_ref())
                && *t == key
            {
                minted = Some(tok);
            }
            if minted.is_none() && !allowed(&st) {
                return Resp::json(401, json!({"title": "unauthenticated"}));
            }
            let config = st.config.as_ref().map(|(id, c)| config_json(id, c));
            Resp::json(
                200,
                json!({"monitor_id": "krm_01", "name": "web-1", "protocol": 1,
                    "server_time_ms": krm::scheduler::now_ms(), "token": minted, "config": config,
                    "poll_wait_s": 55, "status_interval_s": 60, "update_available": false, "latest_agent_version": "0.1.0"}),
            )
        }
        ("GET", "/krm/v1/config") => {
            if !allowed(&state.lock().unwrap()) {
                return Resp::json(401, json!({"title": "unauthenticated"}));
            }
            let have = req.query.get("have").cloned();
            let wait: u64 = req.query.get("wait").and_then(|w| w.parse().ok()).unwrap_or(55);
            state.lock().unwrap().polls += 1;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(wait);
            loop {
                if let Some((id, c)) = state.lock().unwrap().config.clone()
                    && Some(&id) != have.as_ref()
                {
                    return Resp::json(200, json!({"changed": true, "config": config_json(&id, &c)}));
                }
                if tokio::time::Instant::now() >= deadline {
                    return Resp::empty(304);
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }
        ("POST", "/krm/v1/config/ack") => {
            let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
            state.lock().unwrap().acks.push(body);
            Resp::json(200, json!({"applied_version": 1, "state": "online"}))
        }
        ("POST", "/krm/v1/status") => {
            let body: Value = serde_json::from_slice(&req.body).unwrap_or(Value::Null);
            state.lock().unwrap().statuses.push(body);
            Resp::json(200, json!({"state": "online"}))
        }
        ("POST", "/krm/v1/ingest") => {
            let encoding = req.headers.get("content-encoding").cloned();
            assert_eq!(req.headers.get("content-type").map(String::as_str), Some(krm::proto::CONTENT_TYPE));
            let batch = Batch::decode(&decode_body(encoding.as_deref(), &req.body)[..]).expect("a valid batch");
            let rec = Received { auth, agent: req.headers.get("krm-agent").cloned(), encoding, batch: batch.clone() };
            let mut st = state.lock().unwrap();
            st.attempts.push(rec.clone());
            if !allowed(&st) {
                return Resp::json(401, json!({"title": "unauthenticated"}));
            }
            let mut accept_then_fail = false;
            if let Some(s) = st.script.pop_front() {
                match s {
                    Script::Status(426) => {
                        return Resp::json(
                            426,
                            json!({"title": "protocol", "details": {"min_protocol": 2, "max_protocol": 2}}),
                        );
                    }
                    Script::Status(code) => return Resp::json(code, json!({"title": format!("scripted {code}")})),
                    Script::Retry(code, after) => return Resp::retry(code, after),
                    Script::AcceptThen503 => accept_then_fail = true,
                }
            }
            if st.down {
                return Resp::retry(503, 1);
            }
            if st.max_points.is_some_and(|m| batch.points.len() > m) {
                return Resp::json(413, json!({"title": "too large"}));
            }
            let key = (batch.batch_id.clone(), batch.part);
            if !st.seen.insert(key) {
                st.duplicates += 1;
                return Resp::json(200, json!({"accepted": 0, "duplicate": true}));
            }
            st.accepted.push(rec);
            if accept_then_fail {
                return Resp::retry(503, 0);
            }
            Resp::json(200, json!({"accepted": batch.points.len(), "config_version": "krv_1"}))
        }
        _ => Resp::json(404, json!({"title": "not found"})),
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Fake OTLP collector

#[derive(Debug, Default)]
pub struct CollectorState {
    /// (content type or "grpc", headers, request)
    pub metrics: Vec<(String, HashMap<String, String>, ExportMetricsServiceRequest)>,
    /// Bodies sent to other paths (HTTP only).
    pub other: Vec<(String, Vec<u8>)>,
}

#[derive(Clone, Default)]
pub struct FakeCollector {
    pub state: Arc<Mutex<CollectorState>>,
}

impl FakeCollector {
    pub async fn serve_http(&self) -> SocketAddr {
        let state = self.state.clone();
        serve_tcp(Arc::new(move |req: Req| {
            let state = state.clone();
            Box::pin(async move {
                if ["/v1/logs", "/v1/traces"].contains(&req.path.as_str()) {
                    state.lock().unwrap().other.push((req.path, req.body));
                    return Resp::json(200, json!({}));
                }
                if req.path != "/v1/metrics" {
                    return Resp::empty(404);
                }
                let ct = req.headers.get("content-type").cloned().unwrap_or_default();
                let m: ExportMetricsServiceRequest = if ct == "application/json" {
                    serde_json::from_slice(&req.body).expect("OTLP JSON")
                } else {
                    ExportMetricsServiceRequest::decode(&req.body[..]).expect("OTLP protobuf")
                };
                state.lock().unwrap().metrics.push((ct, req.headers, m));
                Resp::json(200, json!({}))
            })
        }))
        .await
    }

    pub async fn serve_grpc(&self) -> SocketAddr {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        let svc = MetricsServiceServer::new(self.clone());
        tokio::spawn(
            tonic::transport::Server::builder()
                .add_service(svc)
                .serve_with_incoming(tonic::transport::server::TcpIncoming::from(l)),
        );
        addr
    }
}

#[tonic::async_trait]
impl MetricsService for FakeCollector {
    async fn export(
        &self,
        req: tonic::Request<ExportMetricsServiceRequest>,
    ) -> Result<tonic::Response<ExportMetricsServiceResponse>, tonic::Status> {
        let headers = req
            .metadata()
            .iter()
            .filter_map(|kv| match kv {
                tonic::metadata::KeyAndValueRef::Ascii(k, v) => {
                    Some((k.as_str().to_string(), v.to_str().unwrap_or("").to_string()))
                }
                _ => None,
            })
            .collect();
        self.state.lock().unwrap().metrics.push(("grpc".into(), headers, req.into_inner()));
        Ok(tonic::Response::new(ExportMetricsServiceResponse { partial_success: None }))
    }
}
