//! JVM: HotSpot's perf-data file (`hsperfdata`), read the way `jstat` reads it, and Jolokia (26 §6.2).
//!
//! The v2 layout and the counter names were checked on JDK 17, 21 and 25 (G1, Serial and ZGC); the recordings are in
//! `tests/fixtures/runtimes/jvm`. Layout (`perfMemory.hpp`): a 32-byte prologue (magic `0xcafec0c0` big-endian, byte
//! order, major 2, minor 0, accessible, used, overflow, modification time, entry offset, entry count), then entries of
//! 20 bytes plus a name and a value (`J` one 64-bit integer, `B` a byte string).

use std::collections::{BTreeMap, HashMap};
use std::io::Read;
use std::path::{Path, PathBuf};

use serde_json::{Value, json};

use super::procs::{inner_pid, temp_dirs};
use super::{Reading, http};
use crate::collect::CollectError;

/// `PerfDataMemorySize` is 32 or 64 KiB unless the JVM was told otherwise.
const MAX_FILE: u64 = 16 << 20;
const HOW: &str = "start the JVM without -XX:-UsePerfData and -XX:+PerfDisableSharedMem, or set an endpoint for \
                   Jolokia or Prometheus";

#[derive(Debug, Clone, PartialEq)]
pub enum Counter {
    Long(i64),
    Text(String),
}

/// Parses a perf-data file. Every offset is checked: the file is in a shared temp directory.
pub fn parse(b: &[u8]) -> Result<BTreeMap<String, Counter>, String> {
    if b.get(..4) != Some(&[0xca, 0xfe, 0xc0, 0xc0]) {
        return Err("not a HotSpot perf-data file".into());
    }
    let little = b.get(4) == Some(&1);
    let int = |b: &[u8], at: usize| -> Option<i32> {
        let v: [u8; 4] = b.get(at..at.checked_add(4)?)?.try_into().ok()?;
        Some(if little { i32::from_le_bytes(v) } else { i32::from_be_bytes(v) })
    };
    let long = |b: &[u8], at: usize| -> Option<i64> {
        let v: [u8; 8] = b.get(at..at.checked_add(8)?)?.try_into().ok()?;
        Some(if little { i64::from_le_bytes(v) } else { i64::from_be_bytes(v) })
    };
    match b.get(5) {
        Some(2) => {}
        v => return Err(format!("perf-data version {} is not supported (only 2)", v.copied().unwrap_or(0))),
    }
    if b.get(7) != Some(&1) {
        return Err("the JVM is still starting".into());
    }
    let (Some(mut at), Some(count)) =
        (int(b, 24).and_then(|v| usize::try_from(v).ok()), int(b, 28).and_then(|v| usize::try_from(v).ok()))
    else {
        return Err("the perf-data header is cut off".into());
    };
    let mut out = BTreeMap::new();
    for _ in 0..count {
        let Some((entry, len)) = int(b, at)
            .and_then(|l| usize::try_from(l).ok())
            .filter(|l| *l >= 20)
            .and_then(|l| Some((b.get(at..at.checked_add(l)?)?, l)))
        else {
            break;
        };
        at += len;
        let (Some(name), Some(size), Some(data)) = (int(entry, 4), int(entry, 8), int(entry, 16)) else { break };
        let text = |from: usize, to: usize| {
            let raw = entry.get(from..to.min(entry.len()))?;
            Some(String::from_utf8_lossy(raw.split(|c| *c == 0).next()?).into_owned())
        };
        let Some(name) = usize::try_from(name).ok().and_then(|n| text(n, entry.len())) else { continue };
        let Ok(data) = usize::try_from(data) else { continue };
        let value = match (entry[12], size) {
            (b'J', 0) => long(entry, data).map(Counter::Long),
            (b'B', n) if n > 0 => text(data, data.saturating_add(n as usize)).map(Counter::Text),
            _ => None,
        };
        if let Some(v) = value {
            out.insert(name, v);
        }
    }
    Ok(out)
}

/// `(host pid, file, modified)` of every perf-data file in the host's temp directories.
pub fn perf_files(root: &Path) -> HashMap<u32, (PathBuf, u64)> {
    let mut out = HashMap::new();
    for dir in temp_dirs(root, 0, None) {
        for user in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            if !user.file_name().to_string_lossy().starts_with("hsperfdata_") {
                continue;
            }
            for f in std::fs::read_dir(user.path()).into_iter().flatten().flatten() {
                let modified = f.metadata().ok().filter(|m| m.is_file()).and_then(|m| m.modified().ok());
                if let (Ok(pid), Some(t)) = (f.file_name().to_string_lossy().parse(), modified) {
                    let t = t.duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
                    out.insert(pid, (f.path(), t));
                }
            }
        }
    }
    out
}

/// The perf-data file of one JVM: `<tmp>/hsperfdata_<user>/<pid>`, in its container's `/tmp` when it runs in one.
pub fn perf_file(root: &Path, pid: u32, tmpdir: Option<&Path>) -> Option<PathBuf> {
    let inner = inner_pid(pid);
    let ids = if inner == pid { vec![pid] } else { vec![inner, pid] };
    temp_dirs(root, pid, tmpdir).into_iter().find_map(|dir| {
        std::fs::read_dir(dir)
            .ok()?
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().starts_with("hsperfdata_"))
            .flat_map(|e| ids.iter().map(move |id| e.path().join(id.to_string())))
            .find(|f| f.is_file())
    })
}

fn load(path: &Path) -> Result<BTreeMap<String, Counter>, CollectError> {
    let mut b = Vec::new();
    std::fs::File::open(path).and_then(|f| f.take(MAX_FILE).read_to_end(&mut b)).map_err(|e| match e.kind() {
        std::io::ErrorKind::PermissionDenied => CollectError::PermissionDenied(format!(
            "cannot read {}: run krm as the JVM's user, or as root (`krm service install --run-as root`)",
            path.display()
        )),
        _ => CollectError::Failed(format!("{}: {e}", path.display())),
    })?;
    parse(&b).map_err(|e| CollectError::Failed(format!("{}: {e}", path.display())))
}

pub fn version(path: &Path) -> Option<String> {
    match load(path).ok()?.remove("java.property.java.version")? {
        Counter::Text(v) => Some(v),
        Counter::Long(_) => None,
    }
}

pub fn hsperfdata(root: &Path, pid: u32, tmpdir: Option<&Path>) -> Result<Reading, CollectError> {
    let path = perf_file(root, pid, tmpdir)
        .ok_or_else(|| CollectError::Unavailable(format!("no hsperfdata file for process {pid}: {HOW}")))?;
    Ok(from_perf(&load(&path)?))
}

/// The metrics of a perf-data file.
pub fn from_perf(c: &BTreeMap<String, Counter>) -> Reading {
    let long = |k: &str| match c.get(k) {
        Some(Counter::Long(v)) => Some(*v as f64),
        _ => None,
    };
    let text = |k: &str| match c.get(k) {
        Some(Counter::Text(v)) => Some(v.as_str()),
        _ => None,
    };
    let ticks = |k: &str| Some(long(k)? / long("sun.os.hrt.frequency").filter(|f| *f > 0.0)?);
    let mut r = Reading::default();
    let mut heap = 0.0;

    let mut pool = |kind: &str, name: &str, base: &str| {
        let labels = [("jvm.memory.type", kind), ("jvm.memory.pool.name", name)];
        let used = long(&format!("{base}.used"));
        if kind == "heap" {
            heap += used.unwrap_or(0.0);
        }
        r.opt("jvm.memory.used", &labels, used);
        r.opt("jvm.memory.committed", &labels, long(&format!("{base}.capacity")));
        // the virtual space of an unlimited pool is reported as a huge number
        let max = long(&format!("{base}.maxCapacity")).filter(|v| *v > 0.0 && *v < (1u64 << 62) as f64);
        r.opt("jvm.memory.limit", &labels, max);
    };
    for g in 0..4 {
        let Some(generation) = text(&format!("sun.gc.generation.{g}.name")) else { continue };
        let spaces =
            (0..8).map(|s| format!("sun.gc.generation.{g}.space.{s}")).filter(|b| c.contains_key(&format!("{b}.used")));
        for base in spaces.collect::<Vec<_>>() {
            // a generation with one space calls it "space"
            let name = text(&format!("{base}.name")).filter(|n| *n != "space").unwrap_or(generation);
            pool("heap", name, &base);
        }
    }
    for (name, base) in [("metaspace", "sun.gc.metaspace"), ("compressed class space", "sun.gc.compressedclassspace")] {
        if c.contains_key(&format!("{base}.used")) {
            pool("non_heap", name, base);
        }
    }
    // ZGC numbers its collectors 0 and 2
    for i in 0..8 {
        let base = format!("sun.gc.collector.{i}");
        let Some(name) = text(&format!("{base}.name")) else { continue };
        r.opt("jvm.gc.collections", &[("jvm.gc.name", name)], long(&format!("{base}.invocations")));
        r.opt("jvm.gc.duration", &[("jvm.gc.name", name)], ticks(&format!("{base}.time")));
    }
    for (metric, k) in [
        ("jvm.thread.count", "java.threads.live"),
        ("jvm.thread.daemon.count", "java.threads.daemon"),
        ("jvm.thread.peak", "java.threads.livePeak"),
        ("jvm.thread.started", "java.threads.started"),
        ("jvm.safepoint.count", "sun.rt.safepoints"),
    ] {
        r.opt(metric, &[], long(k));
    }
    let both = |a: &str, b: &str| Some(long(a)? + long(b).unwrap_or(0.0));
    let loaded = both("java.cls.loadedClasses", "java.cls.sharedLoadedClasses");
    let unloaded = both("java.cls.unloadedClasses", "java.cls.sharedUnloadedClasses");
    r.opt("jvm.class.loaded", &[], loaded);
    r.opt("jvm.class.unloaded", &[], unloaded);
    r.opt("jvm.class.count", &[], loaded.zip(unloaded).map(|(l, u)| l - u));
    r.opt("jvm.compilation.duration", &[], ticks("java.ci.totalTime"));
    // nanoseconds since JDK 17 (the service attached its timer to `os::javaTimeNanos`), ticks before
    let major = text("java.property.java.version")
        .and_then(|v| v.split(['.', '-', '+']).next()?.parse::<u32>().ok())
        .unwrap_or(0);
    let safepoint =
        if major >= 17 { long("sun.rt.safepointTime").map(|v| v / 1e9) } else { ticks("sun.rt.safepointTime") };
    r.opt("jvm.safepoint.duration", &[], safepoint);
    if heap > 0.0 {
        r.push("krm.runtime.memory.heap", &[], heap);
    }
    r
}

/// The MBeans KRM asks Jolokia for, in one bulk `read` request.
fn jolokia_request() -> Value {
    let read = |bean: &str, attrs: &[&str]| json!({"type": "read", "mbean": bean, "attribute": attrs});
    json!([
        read("java.lang:type=MemoryPool,name=*", &["Usage", "Type"]),
        read("java.lang:type=GarbageCollector,name=*", &["CollectionCount", "CollectionTime"]),
        read(
            "java.lang:type=Threading",
            &["ThreadCount", "DaemonThreadCount", "PeakThreadCount", "TotalStartedThreadCount"]
        ),
        read("java.lang:type=ClassLoading", &["LoadedClassCount", "TotalLoadedClassCount", "UnloadedClassCount"]),
        read("java.lang:type=OperatingSystem", &["ProcessCpuLoad"]),
        read("java.lang:type=Compilation", &["TotalCompilationTime"]),
    ])
}

pub async fn jolokia(client: &http::Client) -> Result<Reading, CollectError> {
    let body = client.post_json("/jolokia", &jolokia_request()).await?;
    let v: Value = serde_json::from_slice(&body)
        .map_err(|_| CollectError::Failed("the endpoint did not answer with Jolokia JSON: check its path".into()))?;
    from_jolokia(&v)
}

/// `java.lang:name=G1 Eden Space,type=MemoryPool` → `G1 Eden Space`.
fn bean_name(bean: &str) -> &str {
    bean.split([':', ',']).find_map(|p| p.strip_prefix("name=")).unwrap_or(bean).trim_matches('"')
}

pub fn from_jolokia(v: &Value) -> Result<Reading, CollectError> {
    let answers = v.as_array().filter(|a| !a.is_empty()).ok_or_else(|| {
        let why = v["error"].as_str().unwrap_or("no bulk answer");
        CollectError::Failed(format!("Jolokia: {}", why.chars().take(200).collect::<String>()))
    })?;
    let mut r = Reading::default();
    let mut heap = 0.0;
    for a in answers.iter().filter(|a| a["status"] == 200) {
        let value = &a["value"];
        let num = |v: &Value| v.as_f64().filter(|v| *v >= 0.0);
        let bean = a["request"]["mbean"].as_str().unwrap_or("");
        if bean.contains("MemoryPool") {
            for (name, p) in value.as_object().into_iter().flatten() {
                let kind = if p["Type"] == "HEAP" { "heap" } else { "non_heap" };
                let labels = [("jvm.memory.type", kind), ("jvm.memory.pool.name", bean_name(name))];
                let u = &p["Usage"];
                if kind == "heap" {
                    heap += num(&u["used"]).unwrap_or(0.0);
                }
                r.opt("jvm.memory.used", &labels, num(&u["used"]));
                r.opt("jvm.memory.committed", &labels, num(&u["committed"]));
                r.opt("jvm.memory.limit", &labels, num(&u["max"]));
            }
        } else if bean.contains("GarbageCollector") {
            for (name, g) in value.as_object().into_iter().flatten() {
                let labels = [("jvm.gc.name", bean_name(name))];
                r.opt("jvm.gc.collections", &labels, num(&g["CollectionCount"]));
                r.opt("jvm.gc.duration", &labels, num(&g["CollectionTime"]).map(|ms| ms / 1000.0));
            }
        } else {
            for (metric, key, scale) in [
                ("jvm.thread.count", "ThreadCount", 1.0),
                ("jvm.thread.daemon.count", "DaemonThreadCount", 1.0),
                ("jvm.thread.peak", "PeakThreadCount", 1.0),
                ("jvm.thread.started", "TotalStartedThreadCount", 1.0),
                ("jvm.class.count", "LoadedClassCount", 1.0),
                ("jvm.class.loaded", "TotalLoadedClassCount", 1.0),
                ("jvm.class.unloaded", "UnloadedClassCount", 1.0),
                ("jvm.cpu.recent_utilization", "ProcessCpuLoad", 1.0),
                ("jvm.compilation.duration", "TotalCompilationTime", 1000.0),
            ] {
                r.opt(metric, &[], num(&value[key]).map(|v| v / scale));
            }
        }
    }
    if heap > 0.0 {
        r.push("krm.runtime.memory.heap", &[], heap);
    }
    r.non_empty("Jolokia answered without the java.lang MBeans: allow reading them in its access policy")
}
