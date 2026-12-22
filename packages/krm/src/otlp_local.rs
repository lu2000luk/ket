//! The local OTLP receiver (26 §7.5): OTLP/HTTP (protobuf and JSON, gzip) and OTLP/gRPC for the programs of this
//! machine. Every resource gets `ket.krm.monitor`, and `host.name` and the static labels where it has none; requests
//! then wait in the shipper and its buffer like KRM's own points. A sender gets its answer once the shipper took the
//! request; when there is no room for `WAIT` it is told to retry.

use std::convert::Infallible;
use std::io::Read;
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Bytes, Incoming};
use hyper::header::{CONTENT_ENCODING, CONTENT_TYPE};
use hyper::service::service_fn;
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use opentelemetry_proto::tonic::collector::logs::v1::logs_service_server::{LogsService, LogsServiceServer};
use opentelemetry_proto::tonic::collector::logs::v1::{ExportLogsServiceRequest, ExportLogsServiceResponse};
use opentelemetry_proto::tonic::collector::metrics::v1::metrics_service_server::{
    MetricsService, MetricsServiceServer,
};
use opentelemetry_proto::tonic::collector::metrics::v1::{ExportMetricsServiceRequest, ExportMetricsServiceResponse};
use opentelemetry_proto::tonic::collector::trace::v1::trace_service_server::{TraceService, TraceServiceServer};
use opentelemetry_proto::tonic::collector::trace::v1::{ExportTraceServiceRequest, ExportTraceServiceResponse};
use opentelemetry_proto::tonic::common::v1::KeyValue;
use opentelemetry_proto::tonic::resource::v1::Resource;
use prost::Message;
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch};
use tokio::task::JoinSet;
use tonic::codec::CompressionEncoding;

use crate::collect::selfmon::Stats;
use crate::config::custom::OtlpLocalConfig;
use crate::config::server::ServerConfig;
use crate::logs::Node;
use crate::proto::{OtlpRequest, Signal};
use crate::scheduler::lock;
use crate::transport::Extra;
use crate::transport::otlp::kv;

const DEFAULT_MAX_BODY: usize = 4 << 20;
/// How long a request waits for room in the shipper.
const WAIT: Duration = Duration::from_secs(5);
/// How often a taken port is tried again.
const RETRY: Duration = Duration::from_secs(10);

struct Receiver {
    monitor: KeyValue,
    /// Set where a resource has none.
    defaults: Vec<KeyValue>,
    max_body: usize,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Extra>,
}

impl Receiver {
    fn stamp(&self, r: &mut Option<Resource>) {
        let a = &mut r.get_or_insert_with(Default::default).attributes;
        a.retain(|k| k.key != self.monitor.key);
        a.push(self.monitor.clone());
        for d in &self.defaults {
            if !a.iter().any(|k| k.key == d.key) {
                a.push(d.clone());
            }
        }
    }

    fn metrics(&self, mut m: ExportMetricsServiceRequest) -> OtlpRequest {
        m.resource_metrics.iter_mut().for_each(|r| self.stamp(&mut r.resource));
        OtlpRequest::metrics(m.resource_metrics)
    }

    fn logs(&self, mut m: ExportLogsServiceRequest) -> OtlpRequest {
        m.resource_logs.iter_mut().for_each(|r| self.stamp(&mut r.resource));
        OtlpRequest::logs(m.resource_logs)
    }

    fn traces(&self, mut m: ExportTraceServiceRequest) -> OtlpRequest {
        m.resource_spans.iter_mut().for_each(|r| self.stamp(&mut r.resource));
        OtlpRequest::traces(m.resource_spans)
    }

    /// Hands a request to the shipper; false when it has no room.
    async fn take(&self, r: OtlpRequest) -> bool {
        let (signal, items) = (r.signal(), u64::from(r.items));
        if items == 0 {
            return true;
        }
        let taken = matches!(tokio::time::timeout(WAIT, self.tx.send(Extra::Otlp(r))).await, Ok(Ok(())));
        if taken {
            self.stats.otlp_local.received[signal as usize].fetch_add(items, Ordering::Relaxed);
        } else {
            self.refuse(signal);
        }
        taken
    }

    fn refuse(&self, signal: Signal) {
        self.stats.otlp_local.refused[signal as usize].fetch_add(1, Ordering::Relaxed);
    }

    async fn http(&self, req: Request<Incoming>) -> Response<Full<Bytes>> {
        let Some(signal) = Signal::ALL.into_iter().find(|s| req.uri().path() == format!("/v1/{}", s.as_str())) else {
            return reply(StatusCode::NOT_FOUND, false, "KRM's OTLP receiver has /v1/metrics, /v1/logs and /v1/traces");
        };
        if req.method() != Method::POST {
            return reply(StatusCode::METHOD_NOT_ALLOWED, false, "use POST");
        }
        let json = match req.headers().get(CONTENT_TYPE).and_then(|v| v.to_str().ok()).unwrap_or("") {
            t if t.starts_with("application/json") => true,
            t if t.starts_with("application/x-protobuf") => false,
            _ => {
                self.refuse(signal);
                let why = "send application/x-protobuf or application/json";
                return reply(StatusCode::UNSUPPORTED_MEDIA_TYPE, false, why);
            }
        };
        let request = match self.decode(signal, json, req).await {
            Ok(r) => r,
            Err((status, why)) => {
                self.refuse(signal);
                return reply(status, json, &why);
            }
        };
        if !self.take(request).await {
            let mut r = reply(StatusCode::SERVICE_UNAVAILABLE, json, "KRM has no room right now; try again");
            r.headers_mut().insert(hyper::header::RETRY_AFTER, 5.into());
            return r;
        }
        // an empty Export…ServiceResponse
        let (ct, body) = if json { ("application/json", "{}") } else { ("application/x-protobuf", "") };
        let mut r = Response::new(Full::from(body));
        r.headers_mut().insert(CONTENT_TYPE, hyper::header::HeaderValue::from_static(ct));
        r
    }

    async fn decode(
        &self,
        signal: Signal,
        json: bool,
        req: Request<Incoming>,
    ) -> Result<OtlpRequest, (StatusCode, String)> {
        let max = self.max_body;
        let large = || (StatusCode::PAYLOAD_TOO_LARGE, format!("over max_body_bytes ({max}); send smaller batches"));
        let bad = |e: String| (StatusCode::BAD_REQUEST, format!("not an OTLP {} request: {e}", signal.as_str()));
        let encoding = req.headers().get(CONTENT_ENCODING).map(|v| v.as_bytes().to_ascii_lowercase());
        let body = Limited::new(req.into_body(), max).collect().await.map_err(|_| large())?.to_bytes();
        let body = match encoding.as_deref() {
            None | Some(b"identity" | b"") => body,
            Some(b"gzip") => {
                let mut out = Vec::new();
                let mut r = flate2::read::MultiGzDecoder::new(&body[..]).take(max as u64 + 1);
                r.read_to_end(&mut out).map_err(|e| bad(e.to_string()))?;
                if out.len() > max {
                    return Err(large());
                }
                out.into()
            }
            Some(_) => return Err((StatusCode::UNSUPPORTED_MEDIA_TYPE, "use gzip or no Content-Encoding".into())),
        };
        fn read<T: Message + Default + serde::de::DeserializeOwned>(b: &[u8], json: bool) -> Result<T, String> {
            if json {
                serde_json::from_slice(b).map_err(|e| e.to_string())
            } else {
                T::decode(b).map_err(|e| e.to_string())
            }
        }
        match signal {
            Signal::Metrics => read(&body, json).map(|m| self.metrics(m)),
            Signal::Logs => read(&body, json).map(|m| self.logs(m)),
            Signal::Traces => read(&body, json).map(|m| self.traces(m)),
        }
        .map_err(bad)
    }

    async fn grpc(&self, r: OtlpRequest) -> Result<(), tonic::Status> {
        if self.take(r).await { Ok(()) } else { Err(tonic::Status::unavailable("KRM has no room right now")) }
    }
}

/// An error in the shape OTLP/HTTP asks for: a `google.rpc.Status`, in the encoding of the request.
fn reply(status: StatusCode, json: bool, message: &str) -> Response<Full<Bytes>> {
    #[derive(Clone, PartialEq, Message)]
    struct Status {
        #[prost(int32, tag = "1")]
        code: i32,
        #[prost(string, tag = "2")]
        message: String,
    }
    let (ct, body) = if json {
        ("application/json", serde_json::json!({ "message": message }).to_string().into_bytes())
    } else {
        ("application/x-protobuf", Status { code: 0, message: message.into() }.encode_to_vec())
    };
    let mut r = Response::new(Full::from(body));
    *r.status_mut() = status;
    r.headers_mut().insert(CONTENT_TYPE, hyper::header::HeaderValue::from_static(ct));
    r
}

macro_rules! grpc {
    ($service:ident, $method:ident, $req:ident, $resp:ident) => {
        #[tonic::async_trait]
        impl $service for Receiver {
            async fn export(&self, req: tonic::Request<$req>) -> Result<tonic::Response<$resp>, tonic::Status> {
                self.grpc(self.$method(req.into_inner())).await?;
                Ok(tonic::Response::new($resp::default()))
            }
        }
    };
}
grpc!(MetricsService, metrics, ExportMetricsServiceRequest, ExportMetricsServiceResponse);
grpc!(LogsService, logs, ExportLogsServiceRequest, ExportLogsServiceResponse);
grpc!(TraceService, traces, ExportTraceServiceRequest, ExportTraceServiceResponse);

type View = (Option<OtlpLocalConfig>, std::collections::BTreeMap<String, String>);

fn view(c: &ServerConfig) -> View {
    let o = &c.collectors.otlp_local;
    let on = o.base.enabled == Some(true);
    (on.then(|| OtlpLocalConfig { base: Default::default(), ..o.clone() }), c.labels.clone())
}

/// Listens while the config says so, until `stop`.
pub async fn run(
    mut cfg: watch::Receiver<Arc<ServerConfig>>,
    node: Node,
    stats: Arc<Stats>,
    tx: mpsc::Sender<Extra>,
    mut stop: watch::Receiver<bool>,
) {
    loop {
        let current = view(&cfg.borrow_and_update());
        let (halt, halted) = watch::channel(false);
        let mut tasks = JoinSet::new();
        lock(&stats.otlp_local.errors).clear();
        if let Some(o) = &current.0 {
            let mut defaults = vec![kv("host.name", &node.host_name)];
            defaults.extend(current.1.iter().map(|(k, v)| kv(k, v)));
            let r = Arc::new(Receiver {
                monitor: kv("ket.krm.monitor", &node.monitor),
                defaults,
                max_body: o.max_body_bytes.map_or(DEFAULT_MAX_BODY, |n| n as usize),
                stats: stats.clone(),
                tx: tx.clone(),
            });
            if let Some(a) = o.http_addr() {
                tasks.spawn(listen(a, r.clone(), halted.clone(), serve_http));
            }
            if let Some(a) = o.grpc_addr() {
                tasks.spawn(listen(a, r, halted.clone(), serve_grpc));
            }
        }
        let next = loop {
            tokio::select! {
                r = cfg.changed() => {
                    if r.is_err() {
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
    }
}

/// Binds `addr`, trying again while something else has the port, and serves until `halted`.
async fn listen<F: Future<Output = ()>>(
    addr: String,
    r: Arc<Receiver>,
    mut halted: watch::Receiver<bool>,
    serve: impl Fn(TcpListener, Arc<Receiver>, watch::Receiver<bool>) -> F,
) {
    let Ok(a) = addr.parse::<SocketAddr>() else { return };
    loop {
        match TcpListener::bind(a).await {
            Ok(l) => {
                lock(&r.stats.otlp_local.errors).remove(&addr);
                return serve(l, r, halted).await;
            }
            Err(e) => {
                let why = match e.kind() {
                    std::io::ErrorKind::AddrInUse => {
                        "another program (an OpenTelemetry collector?) has this port; stop it or pick another one"
                            .into()
                    }
                    std::io::ErrorKind::PermissionDenied => format!("{e}; use a port above 1023"),
                    _ => e.to_string(),
                };
                lock(&r.stats.otlp_local.errors).insert(addr.clone(), why);
            }
        }
        tokio::select! {
            _ = tokio::time::sleep(RETRY) => {}
            _ = halted.changed() => return,
        }
    }
}

async fn serve_http(l: TcpListener, r: Arc<Receiver>, mut halted: watch::Receiver<bool>) {
    let mut conns = JoinSet::new();
    loop {
        tokio::select! {
            c = l.accept() => {
                let Ok((io, _)) = c else {
                    // out of file descriptors: wait instead of spinning
                    tokio::time::sleep(Duration::from_millis(100)).await;
                    continue;
                };
                let (r, mut halted) = (r.clone(), halted.clone());
                conns.spawn(async move {
                    let service = service_fn(|req| async { Ok::<_, Infallible>(r.http(req).await) });
                    let conn = hyper::server::conn::http1::Builder::new()
                        .timer(TokioTimer::new())
                        .header_read_timeout(Duration::from_secs(60))
                        .serve_connection(TokioIo::new(io), service);
                    tokio::pin!(conn);
                    tokio::select! {
                        _ = &mut conn => {}
                        _ = halted.changed() => {
                            // the request in progress still gets its answer
                            conn.as_mut().graceful_shutdown();
                            let _ = tokio::time::timeout(WAIT, conn).await;
                        }
                    }
                });
            }
            Some(_) = conns.join_next() => {}
            _ = halted.changed() => break,
        }
    }
    while conns.join_next().await.is_some() {}
}

async fn serve_grpc(l: TcpListener, r: Arc<Receiver>, mut halted: watch::Receiver<bool>) {
    let mut over = halted.clone();
    macro_rules! service {
        ($server:ident) => {
            $server::from_arc(r.clone())
                .accept_compressed(CompressionEncoding::Gzip)
                .max_decoding_message_size(r.max_body)
        };
    }
    let served = tonic::transport::Server::builder()
        .add_service(service!(MetricsServiceServer))
        .add_service(service!(LogsServiceServer))
        .add_service(service!(TraceServiceServer))
        .serve_with_incoming_shutdown(tonic::transport::server::TcpIncoming::from(l), async move {
            let _ = halted.changed().await;
        });
    tokio::select! {
        r = served => if let Err(e) = r {
            eprintln!("krm: otlp_local gRPC: {e}");
        },
        // senders keep gRPC connections open for good, so the shutdown does not wait for them long
        _ = async { let _ = over.changed().await; tokio::time::sleep(WAIT).await } => {}
    }
}
