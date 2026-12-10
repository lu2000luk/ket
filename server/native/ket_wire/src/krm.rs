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

/// Decodes a `krm.v1` `Batch` (already decompressed; the caller caps its size).
pub fn decode(body: &[u8]) -> Result<Batch, KrmError> {
    let b = Batch::decode(body).map_err(|_| KrmError::Invalid)?;
    if b.points.len() > MAX_POINTS || b.defs.len() > MAX_DEFS {
        return Err(KrmError::TooLarge);
    }
    Ok(b)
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
