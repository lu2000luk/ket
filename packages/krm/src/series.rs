//! Series identity, points and the per-monitor cardinality guard (26 §4.1).

use std::borrow::Cow;
use std::collections::HashMap;
use std::hash::Hasher;
use std::sync::Arc;

use serde::Serialize;
use siphasher::sip::SipHasher13;

use crate::semconv::Kind;

/// Sorted `(key, value)` label pairs.
pub type Labels = Vec<(String, String)>;

/// `series_hash` = SipHash-1-3 (keys 0, 0) over the name and the labels sorted by key, each field followed by a 0x00
/// byte: `name 00 k1 00 v1 00 k2 00 v2 00 …`. The server computes the same function (26 §4.1); label keys and values
/// never contain NUL (the pipeline strips it).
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

/// A metric plus a label set (the native protocol's `SeriesDef`, 26 §8.2).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct SeriesDef {
    pub name: String,
    pub kind: Kind,
    pub unit: Cow<'static, str>,
    pub labels: Labels,
    pub hash: u64,
}

impl SeriesDef {
    pub fn new(name: &str, kind: Kind, unit: impl Into<Cow<'static, str>>, mut labels: Labels) -> Self {
        labels.sort();
        let hash = series_hash(name, &labels);
        Self { name: name.to_string(), kind, unit: unit.into(), labels, hash }
    }
}

/// One value of a series; aggregated points also carry their window stats (26 §4.2).
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Point {
    pub series: Arc<SeriesDef>,
    pub ts_ms: i64,
    pub value: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub min: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub p95: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub count: Option<u64>,
}

impl Point {
    pub fn raw(series: Arc<SeriesDef>, ts_ms: i64, value: f64) -> Self {
        Self { series, ts_ms, value, min: None, max: None, p95: None, count: None }
    }
}

/// Series not seen for this long stop counting against `max_series`.
const SERIES_IDLE_MS: i64 = 3_600_000;

/// Per-monitor `max_series` cap: a new series beyond it is dropped and counted (`krm.series.dropped`).
#[derive(Debug)]
pub struct SeriesGuard {
    max: usize,
    seen: HashMap<u64, (Arc<SeriesDef>, i64)>,
    last_sweep_ms: i64,
    pub dropped: u64,
}

impl SeriesGuard {
    pub fn new(max: usize) -> Self {
        Self { max, seen: HashMap::new(), last_sweep_ms: 0, dropped: 0 }
    }

    pub fn set_max(&mut self, max: usize) {
        self.max = max;
    }

    pub fn active(&self) -> usize {
        self.seen.len()
    }

    /// Returns the shared series for `def`, or `None` when it is new and the cap is reached.
    pub fn admit(&mut self, def: SeriesDef, now_ms: i64) -> Option<Arc<SeriesDef>> {
        if now_ms - self.last_sweep_ms >= 60_000 {
            self.seen.retain(|_, (_, seen)| now_ms - *seen < SERIES_IDLE_MS);
            self.last_sweep_ms = now_ms;
        }
        if let Some((s, seen)) = self.seen.get_mut(&def.hash) {
            *seen = now_ms;
            return Some(s.clone());
        }
        if self.seen.len() >= self.max {
            self.dropped += 1;
            return None;
        }
        let s = Arc::new(def);
        self.seen.insert(s.hash, (s.clone(), now_ms));
        Some(s)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn l(pairs: &[(&str, &str)]) -> Labels {
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    #[test]
    fn hash_ignores_label_order() {
        let a = series_hash("system.cpu.utilization", &l(&[("state", "user"), ("cpu", "0")]));
        let b = series_hash("system.cpu.utilization", &l(&[("cpu", "0"), ("state", "user")]));
        assert_eq!(a, b);
        assert_ne!(a, series_hash("system.cpu.utilization", &l(&[("cpu", "0"), ("state", "idle")])));
        // the separator keeps "ab"+"c" apart from "a"+"bc"
        assert_ne!(series_hash("m", &l(&[("ab", "c")])), series_hash("m", &l(&[("a", "bc")])));
    }

    #[test]
    fn guard_caps_new_series_and_keeps_known_ones() {
        let mut g = SeriesGuard::new(2);
        let def = |v: &str| SeriesDef::new("m", Kind::Gauge, "1", l(&[("k", v)]));
        assert!(g.admit(def("a"), 0).is_some());
        assert!(g.admit(def("b"), 0).is_some());
        assert!(g.admit(def("c"), 0).is_none());
        assert!(g.admit(def("a"), 1).is_some());
        assert_eq!(g.dropped, 1);
        // idle series expire and free room
        assert!(g.admit(def("c"), SERIES_IDLE_MS + 60_000).is_some());
        assert_eq!(g.active(), 1);
    }
}
