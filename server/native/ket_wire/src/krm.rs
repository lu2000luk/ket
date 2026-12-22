//! KRM native protocol `krm.v1` (docs/plan/26 §8.2, #552): the messages of `packages/krm/proto/krm.proto` as prost
//! derives written by hand (no `protoc` at build time), the same as the agent's `src/proto.rs`. The batch's OTLP
//! `ResourceLogs` are kept as their encoded bytes (a length-delimited field reads the same as `bytes`); the server
//! decodes them with the OTLP receiver's messages. `series_hash` is the agent's SipHash-1-3 (26 §4.1).

use prost::Message;
use siphasher::sip::SipHasher13;
use std::hash::Hasher;

/// 26 §8.2: at most 50 000 points per batch.
pub const MAX_POINTS: usize = 50_000;
/// Series definitions per batch: every point may name its own series.
pub const MAX_DEFS: usize = 50_000;
/// Labels per series definition (static labels are ≤ 32, 26 §5; the rest come from collectors and scrapes).
pub const MAX_LABELS: usize = 256;
/// Labels in a whole batch.
pub const MAX_BATCH_LABELS: usize = 1_000_000;
/// Encoded `ResourceLogs` per batch.
pub const MAX_LOGS: usize = 50_000;
/// Forwarded OTLP requests per batch (the agent joins them per signal, so it sends one or two).
pub const MAX_OTLP: usize = 100;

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
    /// `opentelemetry.proto.logs.v1.ResourceLogs`, still encoded.
    #[prost(bytes = "vec", repeated, tag = "7")]
    pub logs: Vec<Vec<u8>>,
    #[prost(message, optional, tag = "8")]
    pub stats: Option<AgentStats>,
    #[prost(uint32, tag = "9")]
    pub part: u32,
    #[prost(uint32, tag = "10")]
    pub parts: u32,
    #[prost(message, repeated, tag = "11")]
    pub otlp: Vec<OtlpRequest>,
}

/// What apps sent to the agent's local OTLP receiver (26 §7.5): an encoded `Export*ServiceRequest`.
#[derive(Clone, PartialEq, Message)]
pub struct OtlpRequest {
    /// 0 metrics, 1 logs, 2 traces.
    #[prost(int32, tag = "1")]
    pub signal: i32,
    #[prost(bytes = "vec", tag = "2")]
    pub body: Vec<u8>,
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
    /// `Kind`: 0 unspecified, 1 gauge, 2 counter, 3 histogram (an enum is an int32 varint on the wire).
    #[prost(int32, tag = "3")]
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KrmError {
    /// Not a `Batch` (400 `invalid_frame`).
    Invalid,
    /// Over `MAX_POINTS` / `MAX_DEFS` (413).
    TooLarge,
}

/// Decodes a `krm.v1` `Batch` (already decompressed; the caller caps its size). The repeated fields are counted on
/// the wire first, so an oversized batch (millions of 2-byte empty points or labels) fails before any allocation.
pub fn decode(body: &[u8]) -> Result<Batch, KrmError> {
    precount(body)?;
    Batch::decode(body).map_err(|_| KrmError::Invalid)
}

/// Counts `defs` (5), `points` (6), `logs` (7), `otlp` (11) and the labels (5) of each def against the caps.
fn precount(body: &[u8]) -> Result<(), KrmError> {
    let (mut defs, mut points, mut logs, mut labels) = (0usize, 0usize, 0usize, 0usize);
    let mut otlp = 0usize;
    for_each_field(body, |tag, wire, value| {
        match (tag, wire) {
            (5, 2) => {
                defs += 1;
                let mut own = 0usize;
                for_each_field(value, |t, w, _| {
                    if (t, w) == (5, 2) {
                        own += 1;
                    }
                    Ok(())
                })?;
                labels += own;
                if own > MAX_LABELS {
                    return Err(KrmError::TooLarge);
                }
            }
            (6, 2) => points += 1,
            (7, 2) => logs += 1,
            (11, 2) => otlp += 1,
            _ => {}
        }
        if defs > MAX_DEFS
            || points > MAX_POINTS
            || logs > MAX_LOGS
            || labels > MAX_BATCH_LABELS
            || otlp > MAX_OTLP
        {
            return Err(KrmError::TooLarge);
        }
        Ok(())
    })
}

/// Walks the fields of one message: `f(tag, wire_type, length-delimited payload or empty)`.
fn for_each_field(
    mut buf: &[u8],
    mut f: impl FnMut(u64, u64, &[u8]) -> Result<(), KrmError>,
) -> Result<(), KrmError> {
    while !buf.is_empty() {
        let key = varint(&mut buf)?;
        let (tag, wire) = (key >> 3, key & 7);
        let value: &[u8] = match wire {
            0 => {
                varint(&mut buf)?;
                &[]
            }
            1 => skip(&mut buf, 8)?,
            2 => {
                let n = usize::try_from(varint(&mut buf)?).map_err(|_| KrmError::Invalid)?;
                skip(&mut buf, n)?
            }
            5 => skip(&mut buf, 4)?,
            // groups are not in krm.proto
            _ => return Err(KrmError::Invalid),
        };
        f(tag, wire, value)?;
    }
    Ok(())
}

fn skip<'a>(buf: &mut &'a [u8], n: usize) -> Result<&'a [u8], KrmError> {
    if buf.len() < n {
        return Err(KrmError::Invalid);
    }
    let (head, rest) = buf.split_at(n);
    *buf = rest;
    Ok(head)
}

fn varint(buf: &mut &[u8]) -> Result<u64, KrmError> {
    let mut v = 0u64;
    for i in 0..10 {
        let (&b, rest) = buf.split_first().ok_or(KrmError::Invalid)?;
        *buf = rest;
        v |= u64::from(b & 0x7F) << (7 * i);
        if b < 0x80 {
            return Ok(v);
        }
    }
    Err(KrmError::Invalid)
}

/// `series_hash` = SipHash-1-3 (keys 0, 0) over the name and the labels sorted by key (then value), each field
/// followed by a 0x00 byte: `name 00 k1 00 v1 00 …`. Same function as the agent's `series::series_hash`.
pub fn series_hash(name: &str, labels: &[(String, String)]) -> u64 {
    let mut sorted: Vec<&(String, String)> = labels.iter().collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let mut h = SipHasher13::new_with_keys(0, 0);
    h.write(name.as_bytes());
    h.write_u8(0);
    for (k, v) in sorted {
        h.write(k.as_bytes());
        h.write_u8(0);
        h.write(v.as_bytes());
        h.write_u8(0);
    }
    h.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    // (name, labels, hex hash) of `series_hash.json`
    type HashCase = (String, Vec<(String, String)>, String);

    fn fixture(name: &str) -> String {
        let p = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../../packages/krm/tests/fixtures")
            .join(name);
        std::fs::read_to_string(p).unwrap()
    }

    fn unhex(s: &str) -> Vec<u8> {
        let s: String = s.split_whitespace().collect();
        (0..s.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn decodes_the_agent_golden_batch() {
        let b = decode(&unhex(&fixture("transport/batch.hex"))).unwrap();
        assert_eq!(b.seq, 42);
        assert_eq!(b.batch_id.len(), 16);
        assert_eq!(b.config_version, "krv_01h455vb4pex5vsknk084sn03r");
        assert_eq!(b.defs.len(), 2);
        assert_eq!(b.points.len(), 3);
        assert_eq!(b.defs[0].name, "system.memory.usage");
        assert_eq!(b.defs[1].kind, 2);
        let agg = &b.points[2];
        assert_eq!(
            (agg.min, agg.max, agg.p95, agg.count),
            (Some(500.0), Some(530.0), Some(529.0), Some(10))
        );
        assert_eq!(b.stats.unwrap().points_collected, 3);
        for d in &b.defs {
            let labels: Vec<(String, String)> = d
                .labels
                .iter()
                .map(|l| (l.key.clone(), l.value.clone()))
                .collect();
            assert_eq!(series_hash(&d.name, &labels), d.hash, "{}", d.name);
        }
    }

    #[test]
    fn oversized_repeats_fail_before_decoding() {
        // one def holding 1 M empty labels (field 5 of the def, 2 bytes each)
        let labels = [0x2A, 0x00].repeat(1_000_000);
        let mut def = vec![0x12, 0x01, b'x'];
        def.extend_from_slice(&labels);
        let mut body = vec![0x2A];
        let mut n = def.len();
        while n >= 0x80 {
            body.push((n as u8 & 0x7F) | 0x80);
            n >>= 7;
        }
        body.push(n as u8);
        body.extend_from_slice(&def);
        assert_eq!(decode(&body), Err(KrmError::TooLarge));

        // 50 001 empty points
        assert_eq!(
            decode(&[0x32, 0x00].repeat(MAX_POINTS + 1)),
            Err(KrmError::TooLarge)
        );
        assert!(decode(&[0x32, 0x00].repeat(MAX_POINTS)).is_ok());
        assert_eq!(
            decode(&[0x5A, 0x00].repeat(MAX_OTLP + 1)),
            Err(KrmError::TooLarge)
        );

        // a truncated length is invalid, not a panic
        assert_eq!(decode(&[0x32, 0x05, 0x00]), Err(KrmError::Invalid));
    }

    #[test]
    fn series_hash_matches_the_agent_fixture() {
        let cases: Vec<HashCase> = parse_hash_fixture(&fixture("series_hash.json"));
        assert!(!cases.is_empty());
        for (name, labels, hash) in cases {
            assert_eq!(
                format!("{:016x}", series_hash(&name, &labels)),
                hash,
                "{name}"
            );
        }
    }

    // shortcut: a tiny reader for the fixture's fixed shape (no serde_json in this crate)
    fn parse_hash_fixture(text: &str) -> Vec<HashCase> {
        let strings: Vec<String> = text
            .split('"')
            .enumerate()
            .filter(|(i, _)| i % 2 == 1)
            .map(|(_, s)| s.to_string())
            .collect();
        let mut out = Vec::new();
        let mut it = strings.into_iter().peekable();
        while let Some(tok) = it.next() {
            if tok != "hash" {
                continue;
            }
            let hash = it.next().unwrap();
            assert_eq!(it.next().unwrap(), "labels");
            let mut labels = Vec::new();
            while it.peek().is_some_and(|s| s != "name") {
                let k = it.next().unwrap();
                let v = it.next().unwrap();
                labels.push((k, v));
            }
            assert_eq!(it.next().unwrap(), "name");
            out.push((it.next().unwrap(), labels, hash));
        }
        out
    }

    #[test]
    fn garbage_and_oversized_batches_fail() {
        assert_eq!(decode(&[0xff, 0xff, 0xff]), Err(KrmError::Invalid));
        let big = Batch {
            points: vec![Point::default(); MAX_POINTS + 1],
            ..Default::default()
        };
        assert_eq!(decode(&big.encode_to_vec()), Err(KrmError::TooLarge));
    }
}
