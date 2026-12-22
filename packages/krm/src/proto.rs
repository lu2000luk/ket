//! The native protocol `krm.v1` (26 §8.2): the messages of `proto/krm.proto` as prost derives (written by hand so the
//! build needs no `protoc`; the encoding goldens in `tests/fixtures/transport/` pin them to the `.proto`), batch
//! building from points, the 413 halves, UUIDv7 ids and body compression.

use std::collections::HashMap;
use std::hash::{BuildHasher, Hasher};
use std::io::Write;

use opentelemetry_proto::tonic::collector::logs::v1::ExportLogsServiceRequest;
use opentelemetry_proto::tonic::collector::metrics::v1::ExportMetricsServiceRequest;
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::logs::v1::ResourceLogs;
use opentelemetry_proto::tonic::metrics::v1::ResourceMetrics;
use opentelemetry_proto::tonic::trace::v1::ResourceSpans;
use prost::Message;

use crate::config::server::Compression;
use crate::series;

/// Content type of a native batch body.
pub const CONTENT_TYPE: &str = "application/x-krm-batch+protobuf";

#[derive(Clone, PartialEq, Message)]
pub struct Batch {
    #[prost(bytes = "vec", tag = "1")]
    pub batch_id: Vec<u8>,
    #[prost(uint64, tag = "2")]
    pub seq: u64,
    #[prost(int64, tag = "3")]
    pub sent_at_ms: i64,
    #[prost(string, tag = "4")]
    pub config_version: String,
    #[prost(message, repeated, tag = "5")]
    pub defs: Vec<SeriesDef>,
    #[prost(message, repeated, tag = "6")]
    pub points: Vec<Point>,
    #[prost(message, repeated, tag = "7")]
    pub logs: Vec<ResourceLogs>,
    #[prost(message, optional, tag = "8")]
    pub stats: Option<AgentStats>,
    /// 0 for a whole batch; the halves of piece `h` are `2h` and `2h + 1` (the whole is `h = 1`).
    #[prost(uint32, tag = "9")]
    pub part: u32,
    #[prost(uint32, tag = "10")]
    pub parts: u32,
    /// What the local OTLP receiver took (26 §7.5); a batch with these carries nothing else.
    #[prost(message, repeated, tag = "11")]
    pub otlp: Vec<OtlpRequest>,
}

/// An OTLP export request passed on as it is (plus the monitor's resource attributes).
#[derive(Clone, PartialEq, Message)]
pub struct OtlpRequest {
    #[prost(enumeration = "Signal", tag = "1")]
    pub signal: i32,
    /// The encoded `Export{Metrics,Logs,Trace}ServiceRequest`.
    #[prost(bytes = "vec", tag = "2")]
    pub body: Vec<u8>,
    /// Metrics, log records or spans in it.
    #[prost(uint32, tag = "3")]
    pub items: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, prost::Enumeration)]
#[repr(i32)]
pub enum Signal {
    Metrics = 0,
    Logs = 1,
    Traces = 2,
}

impl Signal {
    pub const ALL: [Signal; 3] = [Signal::Metrics, Signal::Logs, Signal::Traces];

    pub fn as_str(self) -> &'static str {
        match self {
            Signal::Metrics => "metrics",
            Signal::Logs => "logs",
            Signal::Traces => "traces",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, prost::Enumeration)]
#[repr(i32)]
pub enum Kind {
    Unspecified = 0,
    Gauge = 1,
    Counter = 2,
    Histogram = 3,
}

impl From<crate::semconv::Kind> for Kind {
    fn from(k: crate::semconv::Kind) -> Self {
        match k {
            crate::semconv::Kind::Gauge => Kind::Gauge,
            crate::semconv::Kind::Counter => Kind::Counter,
            crate::semconv::Kind::Histogram => Kind::Histogram,
        }
    }
}

#[derive(Clone, PartialEq, Message)]
pub struct Label {
    #[prost(string, tag = "1")]
    pub key: String,
    #[prost(string, tag = "2")]
    pub value: String,
}

#[derive(Clone, PartialEq, Message)]
pub struct SeriesDef {
    #[prost(uint32, tag = "1")]
    pub r#ref: u32,
    #[prost(string, tag = "2")]
    pub name: String,
    #[prost(enumeration = "Kind", tag = "3")]
    pub kind: i32,
    #[prost(string, tag = "4")]
    pub unit: String,
    #[prost(message, repeated, tag = "5")]
    pub labels: Vec<Label>,
    #[prost(fixed64, tag = "6")]
    pub hash: u64,
}

#[derive(Clone, PartialEq, Message)]
pub struct Point {
    #[prost(uint32, tag = "1")]
    pub r#ref: u32,
    #[prost(int64, tag = "2")]
    pub ts_ms: i64,
    #[prost(double, tag = "3")]
    pub value: f64,
    #[prost(double, optional, tag = "4")]
    pub min: Option<f64>,
    #[prost(double, optional, tag = "5")]
    pub max: Option<f64>,
    #[prost(uint64, optional, tag = "6")]
    pub count: Option<u64>,
    #[prost(double, optional, tag = "7")]
    pub p95: Option<f64>,
}

#[derive(Clone, PartialEq, Message)]
pub struct AgentStats {
    #[prost(uint64, tag = "1")]
    pub points_collected: u64,
    #[prost(uint64, tag = "2")]
    pub series_active: u64,
    #[prost(uint64, tag = "3")]
    pub series_dropped: u64,
    #[prost(uint64, tag = "4")]
    pub buffer_bytes: u64,
    #[prost(uint64, tag = "5")]
    pub buffer_batches: u64,
    #[prost(uint64, tag = "6")]
    pub dropped_batches: u64,
    #[prost(uint64, tag = "7")]
    pub dropped_points: u64,
    #[prost(uint64, tag = "8")]
    pub send_errors: u64,
    #[prost(uint64, tag = "9")]
    pub resent_batches: u64,
}

/// Builds a self-contained batch: every series the points use gets a def with a batch-local ref, in order of first
/// use. `offset_ms` shifts every timestamp (clock correction, 26 §4.2).
pub fn build_batch(
    seq: u64,
    batch_id: [u8; 16],
    sent_at_ms: i64,
    config_version: &str,
    points: &[series::Point],
    offset_ms: i64,
) -> Batch {
    let mut refs: HashMap<u64, u32> = HashMap::new();
    let mut defs = Vec::new();
    let mut out = Vec::with_capacity(points.len());
    for p in points {
        let s = &p.series;
        let r = *refs.entry(s.hash).or_insert_with(|| {
            let r = defs.len() as u32;
            defs.push(SeriesDef {
                r#ref: r,
                name: s.name.clone(),
                kind: Kind::from(s.kind) as i32,
                unit: s.unit.to_string(),
                labels: s.labels.iter().map(|(k, v)| Label { key: k.clone(), value: v.clone() }).collect(),
                hash: s.hash,
            });
            r
        });
        out.push(Point {
            r#ref: r,
            ts_ms: p.ts_ms + offset_ms,
            value: p.value,
            min: p.min,
            max: p.max,
            count: p.count,
            p95: p.p95,
        });
    }
    Batch {
        batch_id: batch_id.to_vec(),
        seq,
        sent_at_ms,
        config_version: config_version.to_string(),
        defs,
        points: out,
        ..Default::default()
    }
}

impl Batch {
    /// The two halves of a batch the server refused as too large (413), or `None` when it holds one point, one log
    /// record or one forwarded item. Each half keeps the batch id and seq, only the defs its points use, and the part
    /// number `2h`/`2h + 1`.
    pub fn halves(&self) -> Option<(Batch, Batch)> {
        if let [one] = self.otlp.as_slice() {
            let (a, b) = one.halves()?;
            let h = self.part.max(1);
            let half = |o, part| Batch { otlp: vec![o], part, parts: 0, ..self.clone() };
            return Some((half(a, 2 * h), half(b, 2 * h + 1)));
        }
        if let ([], [one]) = (self.points.as_slice(), self.logs.as_slice()) {
            let (a, b) = halve_logs(vec![one.clone()])?;
            let h = self.part.max(1);
            let half = |logs, part| Batch { logs, part, parts: 0, ..self.clone() };
            return Some((half(a, 2 * h), half(b, 2 * h + 1)));
        }
        if self.points.len() + self.logs.len() <= 1 {
            return None;
        }
        let h = if self.part == 0 { 1 } else { self.part };
        let half = |points: &[Point], logs: &[ResourceLogs], part: u32| {
            let used: std::collections::HashSet<u32> = points.iter().map(|p| p.r#ref).collect();
            Batch {
                defs: self.defs.iter().filter(|d| used.contains(&d.r#ref)).cloned().collect(),
                points: points.to_vec(),
                logs: logs.to_vec(),
                part,
                parts: 0,
                ..self.clone()
            }
        };
        let (pm, lm) = (self.points.len() / 2, self.logs.len() / 2);
        let (pm, lm) = if pm == 0 && lm == 0 { (self.points.len(), 0) } else { (pm, lm) };
        Some((half(&self.points[..pm], &self.logs[..lm], 2 * h), half(&self.points[pm..], &self.logs[lm..], 2 * h + 1)))
    }

    /// Points, log records and forwarded items (for buffer drop counts).
    pub fn point_count(&self) -> u32 {
        let logs: usize = self.logs.iter().flat_map(|r| &r.scope_logs).map(|s| s.log_records.len()).sum();
        (self.points.len() + logs) as u32 + self.otlp.iter().map(|o| o.items).sum::<u32>()
    }
}

/// Splits resource entries in two: the list itself while it has several, else the scopes of the one entry, else the
/// items of its one scope. `None` when a single item is left.
macro_rules! halve {
    ($name:ident, $res:ty, $scopes:ident, $items:ident) => {
        fn $name(mut all: Vec<$res>) -> Option<(Vec<$res>, Vec<$res>)> {
            if all.len() > 1 {
                let b = all.split_off(all.len() / 2);
                return Some((all, b));
            }
            let mut a = all.pop()?;
            let mut b = a.clone();
            if a.$scopes.len() > 1 {
                b.$scopes = a.$scopes.split_off(a.$scopes.len() / 2);
            } else {
                let (sa, sb) = (a.$scopes.first_mut()?, b.$scopes.first_mut()?);
                if sa.$items.len() < 2 {
                    return None;
                }
                sb.$items = sa.$items.split_off(sa.$items.len() / 2);
            }
            Some((vec![a], vec![b]))
        }
    };
}
halve!(halve_logs, ResourceLogs, scope_logs, log_records);
halve!(halve_metrics, ResourceMetrics, scope_metrics, metrics);
halve!(halve_spans, ResourceSpans, scope_spans, spans);

impl OtlpRequest {
    pub fn metrics(resource_metrics: Vec<ResourceMetrics>) -> Self {
        let items = resource_metrics.iter().flat_map(|r| &r.scope_metrics).map(|s| s.metrics.len()).sum::<usize>();
        let body = ExportMetricsServiceRequest { resource_metrics }.encode_to_vec();
        Self { signal: Signal::Metrics as i32, body, items: items as u32 }
    }

    pub fn logs(resource_logs: Vec<ResourceLogs>) -> Self {
        let items = resource_logs.iter().flat_map(|r| &r.scope_logs).map(|s| s.log_records.len()).sum::<usize>();
        let body = ExportLogsServiceRequest { resource_logs }.encode_to_vec();
        Self { signal: Signal::Logs as i32, body, items: items as u32 }
    }

    pub fn traces(resource_spans: Vec<ResourceSpans>) -> Self {
        let items = resource_spans.iter().flat_map(|r| &r.scope_spans).map(|s| s.spans.len()).sum::<usize>();
        let body = ExportTraceServiceRequest { resource_spans }.encode_to_vec();
        Self { signal: Signal::Traces as i32, body, items: items as u32 }
    }

    /// Appends another request of the same signal: concatenated protobuf messages decode as one with both lists.
    pub fn append(&mut self, other: OtlpRequest) {
        self.body.extend(other.body);
        self.items += other.items;
    }

    fn halves(&self) -> Option<(Self, Self)> {
        let b = self.body.as_slice();
        match self.signal() {
            Signal::Metrics => halve_metrics(ExportMetricsServiceRequest::decode(b).ok()?.resource_metrics)
                .map(|(a, b)| (Self::metrics(a), Self::metrics(b))),
            Signal::Logs => halve_logs(ExportLogsServiceRequest::decode(b).ok()?.resource_logs)
                .map(|(a, b)| (Self::logs(a), Self::logs(b))),
            Signal::Traces => halve_spans(ExportTraceServiceRequest::decode(b).ok()?.resource_spans)
                .map(|(a, b)| (Self::traces(a), Self::traces(b))),
        }
    }
}

/// A random u64 from the std hasher's per-process random keys (no RNG dependency for ids and jitter).
pub fn random_u64() -> u64 {
    let mut h = std::collections::hash_map::RandomState::new().build_hasher();
    h.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos());
    h.finish()
}

/// UUIDv7 (RFC 9562): 48-bit Unix ms, version 7, variant 10, 74 random bits.
pub fn uuid_v7(now_ms: i64, rand: u128) -> [u8; 16] {
    let mut b = rand.to_be_bytes();
    b[..6].copy_from_slice(&(now_ms as u64).to_be_bytes()[2..]);
    b[6] = 0x70 | (b[6] & 0x0f);
    b[8] = 0x80 | (b[8] & 0x3f);
    b
}

pub fn new_batch_id(now_ms: i64) -> [u8; 16] {
    uuid_v7(now_ms, (u128::from(random_u64()) << 64) | u128::from(random_u64()))
}

/// The body and its `Content-Encoding` (none for `Compression::None`).
pub fn compress(body: &[u8], c: Compression) -> std::io::Result<(Vec<u8>, Option<&'static str>)> {
    match c {
        Compression::Zstd => Ok((zstd::bulk::compress(body, 3)?, Some("zstd"))),
        Compression::Gzip => {
            let mut e = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            e.write_all(body)?;
            Ok((e.finish()?, Some("gzip")))
        }
        Compression::None => Ok((body.to_vec(), None)),
    }
}

/// Decodes a batch from its protobuf bytes.
pub fn decode(bytes: &[u8]) -> Result<Batch, prost::DecodeError> {
    Batch::decode(bytes)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::semconv::Kind as SKind;
    use crate::series::SeriesDef as SDef;

    fn pt(s: &Arc<SDef>, ts: i64, v: f64) -> series::Point {
        series::Point::raw(s.clone(), ts, v)
    }

    #[test]
    fn batches_carry_each_def_once_and_round_trip() {
        let a = Arc::new(SDef::new("system.memory.usage", SKind::Gauge, "By", vec![("state".into(), "used".into())]));
        let b =
            Arc::new(SDef::new("system.network.io", SKind::Counter, "By", vec![("interface".into(), "eth0".into())]));
        let points = vec![pt(&a, 1000, 1.0), pt(&b, 1000, 2.0), pt(&a, 2000, 3.0)];
        let batch = build_batch(7, [1; 16], 3000, "krv_1", &points, 5);
        assert_eq!(batch.defs.len(), 2);
        assert_eq!(batch.points.iter().map(|p| p.r#ref).collect::<Vec<_>>(), vec![0, 1, 0]);
        assert_eq!(batch.points[0].ts_ms, 1005, "clock offset applied");
        assert_eq!(batch.defs[1].kind, Kind::Counter as i32);
        let bytes = batch.encode_to_vec();
        assert_eq!(decode(&bytes).unwrap(), batch);
    }

    #[test]
    fn halves_keep_id_seq_and_only_their_defs() {
        let a = Arc::new(SDef::new("m.a", SKind::Gauge, "1", vec![]));
        let b = Arc::new(SDef::new("m.b", SKind::Gauge, "1", vec![]));
        let points = vec![pt(&a, 1, 1.0), pt(&a, 2, 1.0), pt(&b, 3, 1.0), pt(&b, 4, 1.0)];
        let batch = build_batch(3, [9; 16], 0, "", &points, 0);
        let (l, r) = batch.halves().unwrap();
        assert_eq!((l.part, r.part), (2, 3));
        assert_eq!((l.seq, r.seq, l.batch_id.clone()), (3, 3, batch.batch_id.clone()));
        assert_eq!(l.defs.len(), 1);
        assert_eq!(r.defs[0].name, "m.b");
        let (ll, lr) = l.halves().unwrap();
        assert_eq!((ll.part, lr.part), (4, 5));
        assert!(ll.halves().is_none(), "one point cannot be split");
    }

    #[test]
    fn logs_and_forwarded_requests_split_down_to_one_item() {
        use opentelemetry_proto::tonic::logs::v1::{LogRecord, ScopeLogs};
        use opentelemetry_proto::tonic::trace::v1::{ScopeSpans, Span};
        let span = |n: &str| Span { name: n.into(), ..Default::default() };
        let spans = |names: &[&str]| ResourceSpans {
            scope_spans: vec![ScopeSpans { spans: names.iter().map(|n| span(n)).collect(), ..Default::default() }],
            ..Default::default()
        };
        let mut req = OtlpRequest::traces(vec![spans(&["a", "b", "c"])]);
        req.append(OtlpRequest::traces(vec![spans(&["d"])]));
        let logs = ResourceLogs {
            scope_logs: vec![ScopeLogs { log_records: vec![LogRecord::default(); 4], ..Default::default() }],
            ..Default::default()
        };
        for batch in [Batch { otlp: vec![req], ..Default::default() }, Batch { logs: vec![logs], ..Default::default() }]
        {
            assert_eq!(batch.point_count(), 4);
            let mut todo = vec![batch];
            let mut leaves = Vec::new();
            while let Some(b) = todo.pop() {
                match b.halves() {
                    Some((l, r)) => todo.extend([l, r]),
                    None => leaves.push(b),
                }
            }
            assert_eq!(leaves.iter().map(Batch::point_count).collect::<Vec<_>>(), [1; 4]);
            let parts: std::collections::HashSet<u32> = leaves.iter().map(|b| b.part).collect();
            assert_eq!(parts.len(), 4, "every piece has its own part number");
        }
    }

    #[test]
    fn uuid_v7_layout() {
        let id = uuid_v7(0x0123_4567_89ab, u128::MAX);
        assert_eq!(&id[..6], &[0x01, 0x23, 0x45, 0x67, 0x89, 0xab]);
        assert_eq!(id[6] >> 4, 7);
        assert_eq!(id[8] >> 6, 0b10);
        assert_ne!(new_batch_id(1), new_batch_id(1));
    }

    #[test]
    fn compression_round_trips() {
        let body = b"krm krm krm krm krm krm".repeat(20);
        let (z, enc) = compress(&body, Compression::Zstd).unwrap();
        assert_eq!(enc, Some("zstd"));
        assert_eq!(zstd::bulk::decompress(&z, 1 << 20).unwrap(), body);
        let (g, enc) = compress(&body, Compression::Gzip).unwrap();
        assert_eq!(enc, Some("gzip"));
        let mut out = Vec::new();
        std::io::Read::read_to_end(&mut flate2::read::GzDecoder::new(&g[..]), &mut out).unwrap();
        assert_eq!(out, body);
        assert_eq!(compress(&body, Compression::None).unwrap(), (body.clone(), None));
    }
}
