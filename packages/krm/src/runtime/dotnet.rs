//! .NET: the diagnostics IPC port every .NET Core 3.0+ process opens, and an EventPipe session for the
//! `System.Runtime` counters (26 §6.2), checked on .NET 8 and .NET 10. `dotnet-counters` is the fallback.
//!
//! Protocol (`ipc-protocol.md` of dotnet/diagnostics): a 20-byte header (`DOTNET_IPC_V1\0`, total size, command set,
//! command, reserved) and a payload; command set 2, command 3 is `CollectTracing2`. The answer is `0xFF 0x00` with the
//! session id, and the nettrace stream follows on the same connection. Closing the connection ends the session.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::watch;
use tokio::task::JoinHandle;

use super::nettrace::{Counter, Field, Parser};
use super::procs::{inner_pid, temp_dirs};
use super::{Reading, spy};
use crate::collect::CollectError;

pub trait Stream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Stream for T {}

fn failed(e: impl std::fmt::Display) -> CollectError {
    CollectError::Failed(format!(".NET diagnostics: {e}"))
}

/// `dotnet-diagnostic-<pid>` (a pipe) or `dotnet-diagnostic-<pid>-<start>-socket`.
fn pid_of(name: &str) -> Option<u32> {
    let rest = name.strip_prefix("dotnet-diagnostic-")?;
    match rest.split_once('-') {
        Some((pid, tail)) if tail.ends_with("socket") => pid.parse().ok(),
        None => rest.parse().ok(),
        _ => None,
    }
}

fn list(dir: &Path) -> impl Iterator<Item = (u32, PathBuf)> {
    std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| Some((pid_of(&e.file_name().to_string_lossy())?, e.path())))
}

/// Every diagnostics endpoint on this machine, by pid.
pub fn endpoints(root: &Path) -> HashMap<u32, PathBuf> {
    if cfg!(windows) {
        return list(Path::new(r"\\.\pipe\")).collect();
    }
    temp_dirs(root, 0, None).iter().flat_map(|d| list(d)).collect()
}

/// The endpoints that may be the process's, best first. .NET removes its socket only on a clean exit, so one of a
/// killed process with the same pid (1 in a container) can still be there: the newest is the running one's.
fn candidates(root: &Path, pid: u32, tmpdir: Option<&Path>) -> Vec<PathBuf> {
    if cfg!(windows) {
        return endpoints(root).remove(&pid).into_iter().collect();
    }
    let inner = inner_pid(pid);
    let made = |f: &PathBuf| std::fs::metadata(f).and_then(|m| m.modified()).ok();
    temp_dirs(root, pid, tmpdir)
        .iter()
        .map(|d| {
            let mut found: Vec<PathBuf> = list(d).filter(|(p, _)| *p == inner || *p == pid).map(|(_, f)| f).collect();
            found.sort_by_cached_key(|f| std::cmp::Reverse(made(f)));
            found
        })
        .find(|found| !found.is_empty())
        .unwrap_or_default()
}

/// Connects to the first of `paths` a process listens on.
async fn connect(paths: &[PathBuf]) -> std::io::Result<Box<dyn Stream>> {
    let mut last = std::io::Error::from(std::io::ErrorKind::NotFound);
    for p in paths {
        match open(p).await {
            Err(e) if matches!(e.kind(), std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound) => {
                last = e;
            }
            r => return r,
        }
    }
    Err(last)
}

async fn open(path: &Path) -> std::io::Result<Box<dyn Stream>> {
    #[cfg(windows)]
    {
        Ok(Box::new(tokio::net::windows::named_pipe::ClientOptions::new().open(path)?))
    }
    #[cfg(unix)]
    {
        Ok(Box::new(tokio::net::UnixStream::connect(path).await?))
    }
}

/// The `CollectTracing2` request for the runtime's counters, once a second.
pub fn collect_request() -> Vec<u8> {
    let text = |s: &str| {
        let mut b = (s.encode_utf16().count() as u32 + 1).to_le_bytes().to_vec();
        b.extend(s.encode_utf16().chain([0]).flat_map(u16::to_le_bytes));
        b
    };
    let mut p = Vec::new();
    p.extend(16u32.to_le_bytes()); // buffer, MB
    p.extend(1u32.to_le_bytes()); // nettrace
    p.push(0); // no rundown: it lists every loaded method
    p.extend(1u32.to_le_bytes()); // providers
    p.extend(0u64.to_le_bytes()); // keywords
    p.extend(4u32.to_le_bytes()); // informational
    p.extend(text("System.Runtime"));
    p.extend(text("EventCounterIntervalSec=1"));
    let mut out = b"DOTNET_IPC_V1\0".to_vec();
    out.extend((20 + p.len() as u16).to_le_bytes());
    out.extend([2, 3, 0, 0]);
    out.extend(p);
    out
}

/// Counters since the session started: gauges hold their newest value, increments add up.
#[derive(Debug, Default, Clone, PartialEq)]
pub struct Counters {
    pub gauges: BTreeMap<String, f64>,
    pub totals: BTreeMap<String, f64>,
}

impl Counters {
    pub fn add(&mut self, c: &Counter) {
        let Some(Field::Text(name)) = c.get("Name") else { return };
        match (c.get("Mean"), c.get("Increment")) {
            (Some(Field::Num(v)), _) => {
                self.gauges.insert(name.clone(), *v);
            }
            (_, Some(Field::Num(v))) => *self.totals.entry(name.clone()).or_default() += v.max(0.0),
            _ => {}
        }
    }

    pub fn reading(&self) -> Reading {
        let g = |k: &str| self.gauges.get(k).copied();
        let t = |k: &str| self.totals.get(k).copied();
        let mut r = Reading::default();
        // the runtime reports megabytes of 1,000,000 bytes and percents
        for (metric, name, scale) in [
            ("dotnet.process.cpu.utilization", "cpu-usage", 0.01),
            ("dotnet.process.memory.working_set", "working-set", 1e6),
            ("dotnet.gc.heap.size", "gc-heap-size", 1e6),
            ("krm.runtime.memory.heap", "gc-heap-size", 1e6),
            ("dotnet.gc.last_collection.memory.committed_size", "gc-committed", 1e6),
            ("dotnet.gc.heap.fragmentation", "gc-fragmentation", 0.01),
            ("dotnet.gc.pause.utilization", "time-in-gc", 0.01),
            ("dotnet.thread_pool.thread.count", "threadpool-thread-count", 1.0),
            ("dotnet.thread_pool.queue.length", "threadpool-queue-length", 1.0),
            ("dotnet.timer.count", "active-timer-count", 1.0),
            ("dotnet.assembly.count", "assembly-count", 1.0),
        ] {
            r.opt(metric, &[], g(name).map(|v| v * scale));
        }
        for (label, name) in [
            ("gen0", "gen-0-size"),
            ("gen1", "gen-1-size"),
            ("gen2", "gen-2-size"),
            ("loh", "loh-size"),
            ("poh", "poh-size"),
        ] {
            r.opt("dotnet.gc.last_collection.heap.size", &[(GENERATION, label)], g(name));
        }
        for (metric, name) in [
            ("dotnet.gc.heap.total_allocated", "alloc-rate"),
            ("dotnet.thread_pool.work_item.count", "threadpool-completed-items-count"),
            ("dotnet.monitor.lock_contentions", "monitor-lock-contention-count"),
            ("dotnet.exceptions", "exception-count"),
        ] {
            r.opt(metric, &[], t(name));
        }
        // a collection of one generation also counts for the ones below it
        let (g0, g1, g2) = (t("gen-0-gc-count"), t("gen-1-gc-count"), t("gen-2-gc-count"));
        let less = |a: Option<f64>, b: Option<f64>| Some((a? - b.unwrap_or(0.0)).max(0.0));
        for (label, v) in [("gen0", less(g0, g1)), ("gen1", less(g1, g2)), ("gen2", g2)] {
            r.opt("dotnet.gc.collections", &[(GENERATION, label)], v);
        }
        r
    }
}

const GENERATION: &str = "dotnet.gc.heap.generation";

#[derive(Default)]
struct State {
    /// The round being received, and the last whole one.
    now: Counters,
    whole: Counters,
    /// Counters of the round so far: the runtime sends each once, so a repeat starts the next round.
    seen: HashSet<String>,
}

/// An open EventPipe session. Counters only count while it is open, so it stays open between reads.
pub struct Session {
    state: Arc<Mutex<State>>,
    rounds: watch::Receiver<u64>,
    task: JoinHandle<Result<(), CollectError>>,
}

impl Session {
    pub async fn open(root: &Path, pid: u32, tmpdir: Option<&Path>) -> Result<Self, CollectError> {
        let s = connect(&candidates(root, pid, tmpdir)).await.map_err(|e| match e.kind() {
            std::io::ErrorKind::ConnectionRefused | std::io::ErrorKind::NotFound => CollectError::Unavailable(format!(
                "process {pid} has no .NET diagnostics port: it needs .NET Core 3.0 or later without \
                 DOTNET_EnableDiagnostics=0 (set options.dotnet_counters_path for the fallback)"
            )),
            std::io::ErrorKind::PermissionDenied => CollectError::PermissionDenied(format!(
                "cannot open the .NET diagnostics port of process {pid}: run krm as its user, or as root \
                 (`krm service install --run-as root`)"
            )),
            _ => failed(e),
        })?;
        Self::start(s).await
    }

    /// Starts the session on an open connection.
    pub async fn start(mut s: Box<dyn Stream>) -> Result<Self, CollectError> {
        s.write_all(&collect_request()).await.map_err(failed)?;
        let mut head = [0u8; 20];
        s.read_exact(&mut head).await.map_err(failed)?;
        if !head.starts_with(b"DOTNET_IPC_V1\0") {
            return Err(failed("unknown answer"));
        }
        let size = usize::from(u16::from_le_bytes([head[14], head[15]])).saturating_sub(20);
        let mut body = vec![0; size];
        s.read_exact(&mut body).await.map_err(failed)?;
        if head[16..18] != [0xff, 0] {
            let code = body.get(..4).map_or(0, |b| u32::from_le_bytes(b.try_into().expect("4 bytes")));
            return Err(failed(format!("the runtime refused the session (error {code:#010x})")));
        }
        let state = Arc::new(Mutex::new(State::default()));
        let (tx, rounds) = watch::channel(0u64);
        let shared = state.clone();
        let task = tokio::spawn(async move {
            let mut parser = Parser::default();
            let mut buf = vec![0u8; 64 << 10];
            while !parser.done {
                let n = s.read(&mut buf).await.map_err(failed)?;
                if n == 0 {
                    break;
                }
                let got = parser.feed(&buf[..n]).map_err(failed)?;
                let mut st = shared.lock().unwrap_or_else(|p| p.into_inner());
                for c in &got {
                    let Some(Field::Text(name)) = c.get("Name") else { continue };
                    if !st.seen.insert(name.clone()) {
                        st.whole = st.now.clone();
                        st.seen = HashSet::from([name.clone()]);
                        tx.send_modify(|n| *n += 1);
                    }
                    st.now.add(c);
                }
            }
            Ok(())
        });
        Ok(Self { state, rounds, task })
    }

    /// The newest whole round; the first read waits for one.
    pub async fn read(&mut self) -> Result<Reading, CollectError> {
        // the sender goes away with the task: then whatever arrived counts
        let _ = self.rounds.wait_for(|n| *n > 0).await;
        if self.task.is_finished() {
            return Err(match (&mut self.task).await {
                Ok(Err(e)) => e,
                _ => failed("the process ended the session"),
            });
        }
        let st = self.state.lock().unwrap_or_else(|p| p.into_inner());
        Ok(st.whole.reading())
    }

    /// Everything a recorded stream held (tests).
    pub async fn drain(mut self) -> Result<Reading, CollectError> {
        (&mut self.task).await.map_err(failed)??;
        Ok(self.state.lock().unwrap_or_else(|p| p.into_inner()).now.reading())
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.task.abort();
    }
}

/// `dotnet-counters collect` for three seconds, read from its JSON file.
pub async fn dotnet_counters(path: String, pid: u32, limit: Duration) -> Result<Reading, CollectError> {
    let name = format!("krm-counters-{}-{pid}-{:016x}.json", std::process::id(), crate::proto::random_u64());
    let file = std::env::temp_dir().join(name);
    let (pid, out) = (pid.to_string(), file.to_string_lossy().into_owned());
    let args = [
        &path,
        "collect",
        "--process-id",
        &pid,
        "--format",
        "json",
        "--duration",
        "00:00:03",
        "--refresh-interval",
        "1",
        "--counters",
        "System.Runtime",
        "--output",
        &out,
    ];
    let ran = spy::run(&args, limit).await;
    let text = std::fs::read(&file);
    let _ = std::fs::remove_file(&file);
    ran?;
    let v = serde_json::from_slice(&text.map_err(failed)?).map_err(|e| failed(format!("dotnet-counters: {e}")))?;
    from_dotnet_counters(&v)
}

/// The JSON of `dotnet-counters collect`. Up to .NET 8 it holds the display names of the event counters, from .NET 9
/// the `System.Runtime` meter. Only gauges are used: rates over three seconds are not totals.
pub fn from_dotnet_counters(v: &Value) -> Result<Reading, CollectError> {
    let mut last: BTreeMap<(&str, &str), f64> = BTreeMap::new();
    for e in v["Events"].as_array().into_iter().flatten().filter(|e| e["counterType"] == "Metric") {
        if let (Some(name), Some(v)) = (e["name"].as_str(), e["value"].as_f64()) {
            last.insert((name, e["tags"].as_str().unwrap_or("")), v);
        }
    }
    let mut r = Reading::default();
    for ((name, tags), v) in last {
        // `dotnet.assembly.count ({assembly})`
        let base = name.split(" (").next().unwrap_or(name);
        let generation = tags.split(',').find_map(|t| t.strip_prefix("gc.heap.generation="));
        for (metric, from, scale) in [
            ("dotnet.process.cpu.utilization", "CPU Usage", 0.01),
            ("dotnet.process.memory.working_set", "Working Set", 1e6),
            ("dotnet.process.memory.working_set", "dotnet.process.memory.working_set", 1.0),
            ("dotnet.gc.heap.size", "GC Heap Size", 1e6),
            ("krm.runtime.memory.heap", "GC Heap Size", 1e6),
            ("dotnet.gc.last_collection.memory.committed_size", "GC Committed Bytes", 1e6),
            ("dotnet.gc.last_collection.memory.committed_size", "dotnet.gc.last_collection.memory.committed_size", 1.0),
            ("dotnet.gc.pause.utilization", "% Time in GC since last GC", 0.01),
            ("dotnet.thread_pool.thread.count", "ThreadPool Thread Count", 1.0),
            ("dotnet.thread_pool.queue.length", "ThreadPool Queue Length", 1.0),
            ("dotnet.timer.count", "Number of Active Timers", 1.0),
            ("dotnet.timer.count", "dotnet.timer.count", 1.0),
            ("dotnet.assembly.count", "Number of Assemblies Loaded", 1.0),
            ("dotnet.assembly.count", "dotnet.assembly.count", 1.0),
        ] {
            if from == base {
                r.push(metric, &[], v * scale);
            }
        }
        let size = match (base, generation) {
            ("Gen 0 Size", _) => Some("gen0"),
            ("Gen 1 Size", _) => Some("gen1"),
            ("Gen 2 Size", _) => Some("gen2"),
            ("LOH Size", _) => Some("loh"),
            _ if name.starts_with("POH (Pinned Object Heap) Size") => Some("poh"),
            ("dotnet.gc.last_collection.heap.size", g) => g,
            _ => None,
        };
        if let Some(g) = size {
            r.push("dotnet.gc.last_collection.heap.size", &[(GENERATION, g)], v);
        }
    }
    r.non_empty("dotnet-counters printed no System.Runtime counters")
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[tokio::test]
    async fn a_socket_left_by_a_killed_process_is_passed_over() {
        let root = std::env::temp_dir().join(format!("krm-dotnet-{:x}", crate::proto::random_u64() as u32));
        std::fs::create_dir_all(root.join("tmp")).unwrap();
        // no process has this id, so only `root` is searched
        let pid = 4_000_000_001;
        let at = |start: u32| root.join(format!("tmp/dotnet-diagnostic-{pid}-{start}-socket"));
        let live = UnixListener::bind(at(1)).unwrap();
        live.set_nonblocking(true).unwrap();
        assert_eq!(connect(&candidates(&root, pid, None)).await.map(|_| ()).map_err(|e| e.kind()), Ok(()));
        // file times are as coarse as the kernel's tick
        std::thread::sleep(Duration::from_millis(50));
        // dropping the listener leaves its file, as a kill does
        drop(UnixListener::bind(at(2)).unwrap());
        let found = candidates(&root, pid, None);
        assert_eq!(found, [at(2), at(1)], "newest first");
        assert!(connect(&found).await.is_ok(), "nobody listens on the newest");
        drop(live);
        let e = Session::open(&root, pid, None).await.err().unwrap();
        std::fs::remove_dir_all(&root).unwrap();
        assert!(matches!(&e, CollectError::Unavailable(m) if m.contains("no .NET diagnostics port")), "{e}");
    }
}
