#![allow(dead_code)]

use std::path::{Path, PathBuf};

use krm::collect::{Collector, Due, Sample};
use krm::config::ServerConfig;
use krm::config::server::ResolvedCollector;

pub fn fixture(rel: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures").join(rel)
}

pub fn resolved(name: &str, cfg: serde_json::Value) -> ResolvedCollector {
    let c: ServerConfig = serde_json::from_value(cfg).unwrap();
    assert!(c.validate().is_empty(), "{:?}", c.validate());
    c.resolve().into_iter().find(|r| r.name == name).unwrap()
}

pub fn run(c: &mut dyn Collector, rc: &ResolvedCollector) -> Vec<Sample> {
    let mut out = Vec::new();
    c.collect(&Due::all_of(rc), &mut out).unwrap();
    out
}

fn matches(s: &Sample, metric: &str, labels: &[(&str, &str)]) -> bool {
    s.metric == metric && labels.iter().all(|(k, v)| s.labels.iter().any(|(a, b)| a == k && b == v))
}

/// The value of the one sample matching `metric` and every pair in `labels`.
pub fn value(samples: &[Sample], metric: &str, labels: &[(&str, &str)]) -> f64 {
    let hits: Vec<&Sample> = samples.iter().filter(|s| matches(s, metric, labels)).collect();
    assert_eq!(hits.len(), 1, "{metric} {labels:?}: {hits:?}");
    hits[0].value
}

pub fn count(samples: &[Sample], metric: &str, labels: &[(&str, &str)]) -> usize {
    samples.iter().filter(|s| matches(s, metric, labels)).count()
}

pub fn label_values(samples: &[Sample], metric: &str, label: &str) -> Vec<String> {
    let mut v: Vec<String> = samples
        .iter()
        .filter(|s| s.metric == metric)
        .filter_map(|s| s.labels.iter().find(|(k, _)| k == label).map(|(_, v)| v.clone()))
        .collect();
    v.sort();
    v.dedup();
    v
}

pub fn close(a: f64, b: f64) -> bool {
    (a - b).abs() < 1e-9
}

/// Copies a fixture tree into a fresh temp dir (so tests can swap files between runs).
pub fn copy_tree(from: &Path) -> PathBuf {
    static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "krm-test-{}-{}-{}",
        std::process::id(),
        from.file_name().unwrap().to_string_lossy(),
        N.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
    ));
    let _ = std::fs::remove_dir_all(&dir);
    copy_dir(from, &dir);
    dir
}

pub fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for e in std::fs::read_dir(from).unwrap() {
        let e = e.unwrap();
        let dest = to.join(e.file_name());
        if e.file_type().unwrap().is_dir() {
            copy_dir(&e.path(), &dest);
        } else {
            std::fs::copy(e.path(), dest).unwrap();
        }
    }
}
