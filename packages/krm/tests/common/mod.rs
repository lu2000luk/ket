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

/// A recorded file tree (`tests/fixtures/trees/<name>.tree`) written into a fresh temp dir. One file holds the whole
/// tree, because cgroup paths are too long to check out on Windows: `@@ <path>` starts a file (`^@` is a NUL byte in
/// it), `-- <path>` removes a directory (in a later recording applied with [`apply_tree`]).
pub fn tree(name: &str) -> PathBuf {
    static N: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let dir = std::env::temp_dir().join(format!("krm-tree-{}-{n}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    apply_tree(&dir, name);
    dir
}

pub fn apply_tree(dir: &Path, name: &str) {
    let src = std::fs::read_to_string(fixture(&format!("trees/{name}.tree"))).unwrap().replace("\r\n", "\n");
    let mut file: Option<(PathBuf, Vec<&str>)> = None;
    let write = |f: Option<(PathBuf, Vec<&str>)>| {
        if let Some((path, lines)) = f {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, (lines.join("\n") + "\n").replace("^@", "\0")).unwrap();
        }
    };
    for l in src.trim_end_matches('\n').split('\n') {
        if let Some(path) = l.strip_prefix("@@ ") {
            write(file.replace((dir.join(path), Vec::new())));
        } else if let Some(path) = l.strip_prefix("-- ") {
            write(file.take());
            std::fs::remove_dir_all(dir.join(path)).unwrap();
        } else if let Some((_, lines)) = &mut file {
            lines.push(l);
        }
    }
    write(file);
}

/// Every sample is a catalog metric of this collector with only the labels the catalog lists (or the ones its
/// description names as optional).
pub fn check_catalog(samples: &[Sample]) {
    for s in samples {
        let m = krm::semconv::metric(s.metric).unwrap_or_else(|| panic!("{} is not in the catalog", s.metric));
        for (k, _) in &s.labels {
            let optional = k.starts_with("container.label.") || k.starts_with("k8s.");
            assert!(optional || m.labels.contains(&k.as_str()), "{} carries the unlisted label {k}", s.metric);
        }
    }
}
