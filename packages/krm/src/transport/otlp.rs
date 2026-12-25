//! OTLP mode (26 §8.3): batches become OTLP `ResourceMetrics` (and `ResourceLogs`) sent over HTTP protobuf, HTTP JSON
//! or gRPC (tonic), to Ket's receiver (`<endpoint>/otlp/v1/…` with the monitor token) or to any collector
//! (`<otlp.endpoint>/v1/…` with the configured headers).
//!
//! Resource attributes: `host.name`, `host.id` (the machine id hash), `os.type`, `host.arch`, `service.name = "krm"`,
//! `ket.krm.monitor` and the static labels; data point attributes are the remaining series labels. Gauges are
//! `Gauge`, counters cumulative (or delta) monotonic `Sum`, and locally aggregated points a `Summary` (count, sum =
//! value × count, quantiles 0 = min, 0.95 = p95, 1 = max) or one `Gauge` per stat (`<name>`, `<name>.min`,
//! `<name>.max`, `<name>.p95`, `<name>.count`) per `otlp.aggregate_as`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::Duration;

use opentelemetry_proto::tonic::collector::logs::v1::ExportLogsServiceRequest;
use opentelemetry_proto::tonic::collector::logs::v1::logs_service_client::LogsServiceClient;
use opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceRequest;
use opentelemetry_proto::tonic::collector::metrics::v1::metrics_service_client::MetricsServiceClient;
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::collector::trace::v1::trace_service_client::TraceServiceClient;
use opentelemetry_proto::tonic::common::v1::{AnyValue, InstrumentationScope, KeyValue, any_value};
use opentelemetry_proto::tonic::metrics::v1::{
    AggregationTemporality, Gauge, Metric, NumberDataPoint, ResourceMetrics, ScopeMetrics, Sum, Summary,
    SummaryDataPoint, metric, number_data_point, summary_data_point,
};
use opentelemetry_proto::tonic::resource::v1::Resource;
use prost::Message;
use reqwest::header;

use super::Outcome;
use super::client::{agent_header, describe, retry_after};
use crate::config::server::{AggregateAs, OtlpConfig, OtlpProtocol, Temporality};
use crate::proto::{Batch, Kind, Signal};

/// What the resource says about this node.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct NodeInfo {
    pub monitor: String,
    pub host_name: String,
    pub host_id: Option<String>,
    pub labels: BTreeMap<String, String>,
}

pub fn kv(k: &str, v: &str) -> KeyValue {
    KeyValue {
        key: k.to_string(),
        value: Some(AnyValue { value: Some(any_value::Value::StringValue(v.to_string())) }),
        ..Default::default()
    }
}

/// `os.type` in the semconv names.
pub fn os_type() -> &'static str {
    match std::env::consts::OS {
        "macos" => "darwin",
        other => other,
    }
}

/// `host.arch` in the semconv names.
pub fn host_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "amd64",
        "aarch64" => "arm64",
        "x86" => "x86",
        other => other,
    }
}

/// Batch → OTLP conversion with its delta state.
#[derive(Debug, Clone)]
pub struct Converter {
    resource: Vec<KeyValue>,
    resource_keys: HashSet<String>,
    aggregate_as: AggregateAs,
    temporality: Temporality,
    /// Delta base per series hash: `(ts_ms, value)` of the newest delivered counter point.
    last: HashMap<u64, (i64, f64)>,
    /// Bases of the last conversion, moved into `last` by [`Converter::commit`] once that batch was delivered, so a
    /// failed batch converts to the same deltas when it is resent from the buffer.
    pending: HashMap<u64, (i64, f64)>,
}

impl Converter {
    pub fn new(node: &NodeInfo, cfg: &OtlpConfig) -> Self {
        let mut resource = vec![kv("host.name", &node.host_name)];
        if let Some(id) = &node.host_id {
            resource.push(kv("host.id", id));
        }
        resource.push(kv("os.type", os_type()));
        resource.push(kv("host.arch", host_arch()));
        resource.push(kv("service.name", "krm"));
        resource.push(kv("ket.krm.monitor", &node.monitor));
        for (k, v) in &node.labels {
            resource.push(kv(k, v));
        }
        let mut resource_keys: HashSet<String> = node.labels.keys().cloned().collect();
        resource_keys.extend(["monitor".to_string(), "host.name".to_string()]);
        Self {
            resource,
            resource_keys,
            aggregate_as: cfg.aggregate_as,
            temporality: cfg.temporality,
            last: HashMap::new(),
            pending: HashMap::new(),
        }
    }

    fn wrap_metrics(&self, metrics: Vec<Metric>) -> ExportMetricsServiceRequest {
        ExportMetricsServiceRequest {
            resource_metrics: vec![ResourceMetrics {
                resource: Some(Resource { attributes: self.resource.clone(), ..Default::default() }),
                scope_metrics: vec![ScopeMetrics {
                    scope: Some(InstrumentationScope {
                        name: "krm".into(),
                        version: crate::VERSION.into(),
                        ..Default::default()
                    }),
                    metrics,
                    schema_url: String::new(),
                }],
                schema_url: String::new(),
            }],
        }
    }

    /// The delta of a counter point. The first point of a series only sets the base; a point not newer than the base
    /// (a buffered batch resent after newer ones were delivered) has no delta, its increase is in theirs.
    fn delta(&mut self, hash: u64, ts_ms: i64, value: f64) -> Option<f64> {
        let prev = self.pending.get(&hash).or_else(|| self.last.get(&hash)).copied();
        if prev.is_some_and(|(ts, _)| ts >= ts_ms) {
            return None;
        }
        self.pending.insert(hash, (ts_ms, value));
        prev.map(|(_, v)| (value - v).max(0.0))
    }

    /// Keeps the delta bases of the last conversion (call once its metrics were delivered).
    pub fn commit(&mut self) {
        self.last.extend(self.pending.drain());
    }

    /// The metrics request of a batch (`None` without points) and its logs request (`None` without logs).
    pub fn convert(
        &mut self,
        batch: &Batch,
    ) -> (Option<ExportMetricsServiceRequest>, Option<ExportLogsServiceRequest>) {
        self.pending.clear();
        let defs: HashMap<u32, &crate::proto::SeriesDef> = batch.defs.iter().map(|d| (d.r#ref, d)).collect();
        let mut metrics: Vec<Metric> = Vec::new();
        let mut index: HashMap<(String, u8), usize> = HashMap::new();
        let mut entry = |name: &str, unit: &str, tag: u8, empty: fn() -> metric::Data| -> usize {
            *index.entry((name.to_string(), tag)).or_insert_with(|| {
                metrics.push(Metric {
                    name: name.into(),
                    unit: unit.into(),
                    data: Some(empty()),
                    ..Default::default()
                });
                metrics.len() - 1
            })
        };
        let mut gauges: Vec<(usize, NumberDataPoint)> = Vec::new();
        let mut sums: Vec<(usize, NumberDataPoint)> = Vec::new();
        let mut summaries: Vec<(usize, SummaryDataPoint)> = Vec::new();
        let temporality = match self.temporality {
            Temporality::Cumulative => AggregationTemporality::Cumulative,
            Temporality::Delta => AggregationTemporality::Delta,
        } as i32;
        for p in &batch.points {
            let Some(d) = defs.get(&p.r#ref) else { continue };
            let attributes: Vec<KeyValue> = d
                .labels
                .iter()
                .filter(|l| !self.resource_keys.contains(&l.key))
                .map(|l| kv(&l.key, &l.value))
                .collect();
            let time_unix_nano = u64::try_from(p.ts_ms).unwrap_or(0).saturating_mul(1_000_000);
            let ndp = |v: f64| NumberDataPoint {
                attributes: attributes.clone(),
                time_unix_nano,
                value: Some(number_data_point::Value::AsDouble(v)),
                ..Default::default()
            };
            if Kind::try_from(d.kind) == Ok(Kind::Counter) {
                let v = match self.temporality {
                    Temporality::Cumulative => Some(p.value),
                    Temporality::Delta => self.delta(d.hash, p.ts_ms, p.value),
                };
                if let Some(v) = v {
                    let i = entry(&d.name, &d.unit, 1, || {
                        metric::Data::Sum(Sum { data_points: vec![], aggregation_temporality: 0, is_monotonic: true })
                    });
                    sums.push((i, ndp(v)));
                }
                continue;
            }
            match (p.count, self.aggregate_as) {
                (Some(count), AggregateAs::Summary) => {
                    let quantile_values = [(0.0, p.min), (0.95, p.p95), (1.0, p.max)]
                        .into_iter()
                        .filter_map(|(q, v)| v.map(|value| summary_data_point::ValueAtQuantile { quantile: q, value }))
                        .collect();
                    let i = entry(&d.name, &d.unit, 2, || metric::Data::Summary(Summary { data_points: vec![] }));
                    summaries.push((
                        i,
                        SummaryDataPoint {
                            attributes: attributes.clone(),
                            time_unix_nano,
                            count,
                            sum: p.value * count as f64,
                            quantile_values,
                            ..Default::default()
                        },
                    ));
                }
                (Some(count), AggregateAs::Gauges) => {
                    let stats = [
                        ("", Some(p.value)),
                        (".min", p.min),
                        (".max", p.max),
                        (".p95", p.p95),
                        (".count", Some(count as f64)),
                    ];
                    for (suffix, v) in stats {
                        if let Some(v) = v {
                            let unit = if suffix == ".count" { "1" } else { d.unit.as_str() };
                            let i = entry(&format!("{}{suffix}", d.name), unit, 0, || {
                                metric::Data::Gauge(Gauge { data_points: vec![] })
                            });
                            gauges.push((i, ndp(v)));
                        }
                    }
                }
                (None, _) => {
                    let i = entry(&d.name, &d.unit, 0, || metric::Data::Gauge(Gauge { data_points: vec![] }));
                    gauges.push((i, ndp(p.value)));
                }
            }
        }
        for (i, dp) in gauges {
            if let Some(metric::Data::Gauge(g)) = &mut metrics[i].data {
                g.data_points.push(dp);
            }
        }
        for (i, dp) in sums {
            if let Some(metric::Data::Sum(s)) = &mut metrics[i].data {
                s.aggregation_temporality = temporality;
                s.data_points.push(dp);
            }
        }
        for (i, dp) in summaries {
            if let Some(metric::Data::Summary(s)) = &mut metrics[i].data {
                s.data_points.push(dp);
            }
        }
        let m = (!metrics.is_empty()).then(|| self.wrap_metrics(metrics));
        let logs = (!batch.logs.is_empty()).then(|| {
            let mut resource_logs = batch.logs.clone();
            for rl in &mut resource_logs {
                let r = rl.resource.get_or_insert_with(Default::default);
                for a in &self.resource {
                    if !r.attributes.iter().any(|x| x.key == a.key) {
                        r.attributes.push(a.clone());
                    }
                }
            }
            ExportLogsServiceRequest { resource_logs }
        });
        (m, logs)
    }
}

/// Where OTLP goes.
#[derive(Debug, Clone)]
enum Target {
    Http { client: reqwest::Client, urls: [String; 3], json: bool },
    Grpc { channel: tonic::transport::Channel },
}

#[derive(Debug, Clone)]
pub struct OtlpSender {
    target: Target,
    headers: Vec<(String, String)>,
    timeout: Duration,
    pub converter: Converter,
    /// What the receiver took of a batch that is not done: a retry leaves it out.
    accepted: Accepted,
}

/// The signals taken of the batch `id`, each with the part of it (`Batch::halves`: part p splits into 2p and 2p + 1).
#[derive(Debug, Clone, Default)]
struct Accepted {
    id: Vec<u8>,
    parts: HashSet<(u32, Signal)>,
}

impl Accepted {
    /// Whether the signal of this part was taken, alone or in the part it was split from.
    fn has(&mut self, batch: &Batch, signal: Signal) -> bool {
        if self.id != batch.batch_id {
            *self = Self { id: batch.batch_id.clone(), parts: HashSet::new() };
        }
        std::iter::successors(Some(batch.part.max(1)), |p| Some(p / 2).filter(|p| *p > 0))
            .any(|p| self.parts.contains(&(p, signal)))
    }

    fn add(&mut self, batch: &Batch, signal: Signal) {
        self.parts.insert((batch.part.max(1), signal));
    }
}

/// Where Ket is, for OTLP to Ket's own receiver.
pub struct KetTarget<'a> {
    pub client: &'a reqwest::Client,
    pub base: &'a str,
    pub token: Option<&'a str>,
    /// Ket over a Unix socket or named pipe (gRPC needs a URL).
    pub local: bool,
}

impl OtlpSender {
    /// `cfg.endpoint` set: that collector; otherwise Ket's receiver at `ket`. `external_client` builds the HTTP client
    /// for an external collector.
    pub fn new(
        cfg: &OtlpConfig,
        timeout: Duration,
        node: &NodeInfo,
        ket: Option<KetTarget<'_>>,
        external_client: &dyn Fn() -> Result<reqwest::Client, String>,
        ca_pem: Option<Vec<u8>>,
    ) -> Result<Self, String> {
        let converter = Converter::new(node, cfg);
        let (base, path, mut headers, client) = match (&cfg.endpoint, &ket) {
            (Some(ep), _) => (ep.trim_end_matches('/').to_string(), "/v1", Vec::new(), None),
            (None, Some(k)) => {
                if k.local && cfg.protocol == OtlpProtocol::Grpc {
                    return Err("transport.otlp: gRPC to Ket needs an https:// endpoint, not a socket or pipe".into());
                }
                let auth = k.token.map(|t| ("authorization".to_string(), format!("Bearer {t}")));
                (k.base.to_string(), "/otlp/v1", auth.into_iter().collect(), Some(k.client.clone()))
            }
            (None, None) => return Err("transport.otlp.endpoint is required without a Ket endpoint".into()),
        };
        headers.extend(cfg.headers.iter().map(|(k, v)| (k.to_ascii_lowercase(), v.clone())));
        let target = match cfg.protocol {
            OtlpProtocol::Grpc => {
                let mut ep = tonic::transport::Endpoint::from_shared(base.clone())
                    .map_err(|e| format!("transport.otlp: {e}"))?
                    .timeout(timeout)
                    .user_agent(format!("krm/{}", agent_header()))
                    .map_err(|e| format!("transport.otlp: {e}"))?;
                if base.starts_with("https://") {
                    let mut tls = tonic::transport::ClientTlsConfig::new().with_native_roots();
                    if let Some(pem) = ca_pem {
                        tls = tls.ca_certificate(tonic::transport::Certificate::from_pem(pem));
                    }
                    ep = ep.tls_config(tls).map_err(|e| format!("transport.otlp tls: {e}"))?;
                }
                Target::Grpc { channel: ep.connect_lazy() }
            }
            p => Target::Http {
                client: match client {
                    Some(c) => c,
                    None => external_client()?,
                },
                urls: Signal::ALL.map(|s| format!("{base}{path}/{}", s.as_str())),
                json: p == OtlpProtocol::HttpJson,
            },
        };
        Ok(Self { target, headers, timeout, converter, accepted: Accepted::default() })
    }

    pub async fn send(&mut self, batch: &Batch) -> Outcome {
        let (metrics, logs) = self.converter.convert(batch);
        if let Some(m) = metrics
            && !self.accepted.has(batch, Signal::Metrics)
        {
            let o = self.export(Signal::Metrics, &m).await;
            if !matches!(o, Outcome::Ok { .. }) {
                return o;
            }
            self.converter.commit();
            self.accepted.add(batch, Signal::Metrics);
        }
        if let Some(l) = logs
            && !self.accepted.has(batch, Signal::Logs)
        {
            let o = self.export(Signal::Logs, &l).await;
            if !matches!(o, Outcome::Ok { .. }) {
                return o;
            }
            self.accepted.add(batch, Signal::Logs);
        }
        // a batch holds one forwarded request, so a failed one never repeats another
        for r in &batch.otlp {
            let b = r.body.as_slice();
            let o = match r.signal() {
                Signal::Metrics => match ExportMetricsServiceRequest::decode(b) {
                    Ok(m) => self.export(Signal::Metrics, &m).await,
                    Err(e) => Outcome::Rejected(e.to_string()),
                },
                Signal::Logs => match ExportLogsServiceRequest::decode(b) {
                    Ok(m) => self.export(Signal::Logs, &m).await,
                    Err(e) => Outcome::Rejected(e.to_string()),
                },
                Signal::Traces => match ExportTraceServiceRequest::decode(b) {
                    Ok(m) => self.export(Signal::Traces, &m).await,
                    Err(e) => Outcome::Rejected(e.to_string()),
                },
            };
            if !matches!(o, Outcome::Ok { .. }) {
                return o;
            }
        }
        if batch.part <= 1 {
            self.accepted = Accepted::default();
        }
        Outcome::Ok { config_version: None, duplicate: false }
    }

    async fn export<T: Export>(&self, signal: Signal, msg: &T) -> Outcome {
        match &self.target {
            Target::Http { client, urls, json } => self.post(client, &urls[signal as usize], *json, msg).await,
            Target::Grpc { channel } => grpc_outcome(T::grpc(channel.clone(), self.grpc_request(msg.clone())).await),
        }
    }

    fn grpc_request<T>(&self, msg: T) -> tonic::Request<T> {
        let mut r = tonic::Request::new(msg);
        r.set_timeout(self.timeout);
        for (k, v) in &self.headers {
            if let (Ok(k), Ok(v)) =
                (k.parse::<tonic::metadata::AsciiMetadataKey>(), v.parse::<tonic::metadata::AsciiMetadataValue>())
            {
                r.metadata_mut().insert(k, v);
            }
        }
        r
    }

    async fn post<T: Message + serde::Serialize>(
        &self,
        client: &reqwest::Client,
        url: &str,
        json: bool,
        msg: &T,
    ) -> Outcome {
        let (body, ct) = if json {
            (serde_json::to_vec(msg).unwrap_or_default(), "application/json")
        } else {
            (msg.encode_to_vec(), "application/x-protobuf")
        };
        let mut r =
            client.post(url).timeout(self.timeout).header(header::CONTENT_TYPE, ct).header("krm-agent", agent_header());
        for (k, v) in &self.headers {
            r = r.header(k.as_str(), v.as_str());
        }
        match r.body(body).send().await {
            Ok(resp) if resp.status().is_success() => Outcome::Ok { config_version: None, duplicate: false },
            Ok(resp) => {
                let s = resp.status().as_u16();
                let ra = retry_after(resp.headers());
                let text: String = resp.text().await.unwrap_or_default().chars().take(300).collect();
                super::classify(s, ra, &text)
            }
            Err(e) => Outcome::Retry(None, describe(&e)),
        }
    }
}

/// An export request and its gRPC method.
trait Export: Message + serde::Serialize + Clone + 'static {
    fn grpc(
        channel: tonic::transport::Channel,
        req: tonic::Request<Self>,
    ) -> impl Future<Output = Result<(), tonic::Status>> + Send;
}

macro_rules! export {
    ($req:ty, $client:ident) => {
        impl Export for $req {
            async fn grpc(channel: tonic::transport::Channel, req: tonic::Request<Self>) -> Result<(), tonic::Status> {
                $client::new(channel).export(req).await.map(|_| ())
            }
        }
    };
}
export!(ExportMetricsServiceRequest, MetricsServiceClient);
export!(ExportLogsServiceRequest, LogsServiceClient);
export!(ExportTraceServiceRequest, TraceServiceClient);

/// gRPC status → outcome: unavailable and exhausted retry, auth stops, bad input drops.
pub fn grpc_outcome(r: Result<(), tonic::Status>) -> Outcome {
    use tonic::Code;
    match r {
        Ok(()) => Outcome::Ok { config_version: None, duplicate: false },
        Err(s) => {
            let msg: String = s.message().chars().take(300).collect();
            match s.code() {
                Code::Unauthenticated | Code::PermissionDenied => Outcome::Unauthorized(msg),
                Code::InvalidArgument | Code::Unimplemented | Code::FailedPrecondition | Code::AlreadyExists => {
                    Outcome::Rejected(msg)
                }
                Code::OutOfRange => Outcome::TooLarge,
                _ => Outcome::Retry(None, format!("grpc {:?}: {msg}", s.code())),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::config::server::Stat;
    use crate::semconv::Kind as SKind;
    use crate::series::{Point, SeriesDef};

    fn node() -> NodeInfo {
        NodeInfo {
            monitor: "web-1".into(),
            host_name: "h1".into(),
            host_id: Some("abc".into()),
            labels: BTreeMap::from([("dc".to_string(), "fra1".to_string())]),
        }
    }

    fn labels(extra: &[(&str, &str)]) -> Vec<(String, String)> {
        let mut l: Vec<(String, String)> =
            vec![("monitor".into(), "web-1".into()), ("host.name".into(), "h1".into()), ("dc".into(), "fra1".into())];
        l.extend(extra.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        l
    }

    #[test]
    fn kinds_resources_and_attributes() {
        let _ = Stat::Avg;
        let g = Arc::new(SeriesDef::new("system.memory.usage", SKind::Gauge, "By", labels(&[("state", "used")])));
        let c = Arc::new(SeriesDef::new("system.network.io", SKind::Counter, "By", labels(&[("interface", "eth0")])));
        let mut agg = Point::raw(g.clone(), 3000, 5.0);
        (agg.min, agg.max, agg.p95, agg.count) = (Some(1.0), Some(9.0), Some(8.0), Some(4));
        let pts =
            vec![Point::raw(g.clone(), 1000, 1.0), Point::raw(c.clone(), 1000, 10.0), Point::raw(c, 2000, 15.0), agg];
        let batch = crate::proto::build_batch(1, [0; 16], 0, "", &pts, 0);

        let mut conv = Converter::new(&node(), &OtlpConfig::default());
        let (m, logs) = conv.convert(&batch);
        assert!(logs.is_none());
        let rm = &m.unwrap().resource_metrics[0];
        let rattrs: Vec<&str> = rm.resource.as_ref().unwrap().attributes.iter().map(|a| a.key.as_str()).collect();
        assert_eq!(rattrs, ["host.name", "host.id", "os.type", "host.arch", "service.name", "ket.krm.monitor", "dc"]);
        let ms = &rm.scope_metrics[0].metrics;
        let names: Vec<&str> = ms.iter().map(|m| m.name.as_str()).collect();
        assert_eq!(names, ["system.memory.usage", "system.network.io", "system.memory.usage"]);
        match &ms[0].data {
            Some(metric::Data::Gauge(g)) => {
                assert_eq!(g.data_points.len(), 1);
                assert_eq!(g.data_points[0].attributes, vec![kv("state", "used")], "resource labels stay off points");
                assert_eq!(g.data_points[0].time_unix_nano, 1_000_000_000);
            }
            other => panic!("{other:?}"),
        }
        match &ms[1].data {
            Some(metric::Data::Sum(s)) => {
                assert!(s.is_monotonic);
                assert_eq!(s.aggregation_temporality, AggregationTemporality::Cumulative as i32);
                assert_eq!(s.data_points.len(), 2);
            }
            other => panic!("{other:?}"),
        }
        match &ms[2].data {
            Some(metric::Data::Summary(s)) => {
                let dp = &s.data_points[0];
                assert_eq!((dp.count, dp.sum), (4, 20.0));
                assert_eq!(
                    dp.quantile_values.iter().map(|q| (q.quantile, q.value)).collect::<Vec<_>>(),
                    vec![(0.0, 1.0), (0.95, 8.0), (1.0, 9.0)]
                );
            }
            other => panic!("{other:?}"),
        }

        let cfg =
            OtlpConfig { aggregate_as: AggregateAs::Gauges, temporality: Temporality::Delta, ..Default::default() };
        let mut conv = Converter::new(&node(), &cfg);
        let rm = conv.convert(&batch).0.unwrap();
        let names: Vec<&str> =
            rm.resource_metrics[0].scope_metrics[0].metrics.iter().map(|m| m.name.as_str()).collect();
        assert_eq!(
            names,
            [
                "system.memory.usage",
                "system.network.io",
                "system.memory.usage.min",
                "system.memory.usage.max",
                "system.memory.usage.p95",
                "system.memory.usage.count"
            ]
        );
        match &rm.resource_metrics[0].scope_metrics[0].metrics[1].data {
            Some(metric::Data::Sum(s)) => {
                assert_eq!(s.aggregation_temporality, AggregationTemporality::Delta as i32);
                assert_eq!(s.data_points.len(), 1, "the first counter point only sets the base");
                assert_eq!(s.data_points[0].value, Some(number_data_point::Value::AsDouble(5.0)));
            }
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn delta_bases_move_only_on_commit() {
        let cfg = OtlpConfig { temporality: Temporality::Delta, ..Default::default() };
        let mut conv = Converter::new(&node(), &cfg);
        let def = crate::proto::SeriesDef { r#ref: 1, hash: 7, kind: Kind::Counter as i32, ..Default::default() };
        let at = |ts_ms: i64, value: f64| Batch {
            defs: vec![def.clone()],
            points: vec![crate::proto::Point { r#ref: 1, ts_ms, value, ..Default::default() }],
            ..Default::default()
        };
        let sum = |conv: &mut Converter, b: &Batch| -> Option<f64> {
            let m = conv.convert(b).0?;
            match &m.resource_metrics[0].scope_metrics[0].metrics[0].data {
                Some(metric::Data::Sum(s)) => match s.data_points[0].value {
                    Some(number_data_point::Value::AsDouble(v)) => Some(v),
                    _ => None,
                },
                _ => None,
            }
        };
        assert_eq!(sum(&mut conv, &at(1, 10.0)), None, "the first point sets the base");
        conv.commit();
        // a failed send: the same batch converts to the same delta when resent
        assert_eq!(sum(&mut conv, &at(2, 15.0)), Some(5.0));
        assert_eq!(sum(&mut conv, &at(2, 15.0)), Some(5.0));
        // a newer live batch delivered first, then the buffered one: the increase is counted once
        assert_eq!(sum(&mut conv, &at(3, 18.0)), Some(8.0));
        conv.commit();
        assert_eq!(sum(&mut conv, &at(2, 15.0)), None);
        assert_eq!(sum(&mut conv, &at(4, 20.0)), Some(2.0));
    }

    #[test]
    fn grpc_codes() {
        assert!(matches!(grpc_outcome(Err(tonic::Status::unavailable("x"))), Outcome::Retry(..)));
        assert!(matches!(grpc_outcome(Err(tonic::Status::unauthenticated("x"))), Outcome::Unauthorized(_)));
        assert!(matches!(grpc_outcome(Err(tonic::Status::invalid_argument("x"))), Outcome::Rejected(_)));
    }
}
