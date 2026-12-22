//! Language runtimes (26 §6, #548): the readings of every method against recorded answers and local fakes, the
//! collector around them, and the BEAM attach against a real `erl` node when one is installed.

mod common;

use std::collections::{BTreeSet, HashMap};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use common::*;
use krm::collect::selfmon::Stats;
use krm::collect::{CollectError, Collector, Due, Sample};
use krm::config::runtimes::{Runtime, RuntimeTarget};
use krm::custom::promtext;
use krm::runtime::procs::{Detail, Proc, ProcSource};
use krm::runtime::{self, Reading, RuntimesCollector, dotnet, exporters, go, jvm, node, php, spy};
use krm::semconv;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

fn load(rel: &str) -> Vec<u8> {
    std::fs::read(fixture(&format!("runtimes/{rel}"))).unwrap()
}

fn text(rel: &str) -> String {
    String::from_utf8(load(rel)).unwrap()
}

fn js(rel: &str) -> Value {
    serde_json::from_slice(&load(rel)).unwrap()
}

/// The samples of a reading, after checking each against the catalog.
fn checked(r: Reading) -> Vec<Sample> {
    let mut seen = BTreeSet::new();
    for s in &r.samples {
        let m = semconv::metric(s.metric).unwrap_or_else(|| panic!("{} is not in the catalog", s.metric));
        assert_eq!(m.collector, "runtimes", "{}", s.metric);
        for (k, _) in &s.labels {
            assert!(m.labels.contains(&k.as_str()), "{} does not declare {k}", s.metric);
        }
        assert!(s.value.is_finite() && s.value >= 0.0, "{s:?}");
        assert!(seen.insert((s.metric, s.labels.clone())), "twice: {s:?}");
    }
    r.samples
}

fn exporter(runtime: Runtime, rel: &str) -> Vec<Sample> {
    checked(exporters::map(runtime, promtext::lines(&text(rel))).unwrap())
}

// ---------------------------------------------------------------------------------------------------------------
// JVM

const POOL: &str = "jvm.memory.pool.name";

#[test]
fn hsperfdata_of_jdk_17_21_and_25() {
    for (file, version, collectors, pools) in [
        ("g1-17", "17.", 3, &["compressed class space", "eden", "metaspace", "old", "s0", "s1"][..]),
        ("g1-21", "21.", 3, &["compressed class space", "eden", "metaspace", "old", "s0", "s1"]),
        ("g1-25", "25", 3, &["compressed class space", "eden", "metaspace", "old", "s0", "s1"]),
        ("serial-21", "21.", 2, &["compressed class space", "eden", "metaspace", "old", "s0", "s1"]),
        ("zgc-25", "25", 2, &["compressed class space", "metaspace", "old", "young"]),
    ] {
        let path = fixture(&format!("runtimes/jvm/{file}.hsperf"));
        assert!(jvm::version(&path).unwrap().starts_with(version), "{file}");
        let s = checked(jvm::from_perf(&jvm::parse(&std::fs::read(&path).unwrap()).unwrap()));
        assert_eq!(label_values(&s, "jvm.memory.used", POOL), pools, "{file}");
        assert_eq!(count(&s, "jvm.gc.collections", &[]), collectors, "{file}");
        assert_eq!(value(&s, "jvm.thread.count", &[]), 8.0, "{file}");
        assert_eq!(value(&s, "jvm.thread.daemon.count", &[]), 7.0, "{file}");
        let classes = value(&s, "jvm.class.count", &[]);
        assert!((500.0..900.0).contains(&classes), "{file}: {classes}");
        // seconds, whatever unit the counter had: the demo ran for a few seconds
        for m in ["jvm.safepoint.duration", "jvm.compilation.duration"] {
            let v = value(&s, m, &[]);
            assert!(v > 0.0 && v < 1.0, "{file} {m}: {v}");
        }
        assert!(value(&s, "krm.runtime.memory.heap", &[]) > 5e5, "{file}");
    }
}

#[test]
fn hsperfdata_values_are_the_ones_jcmd_prints() {
    let s = checked(jvm::from_perf(&jvm::parse(&load("jvm/g1-21.hsperf")).unwrap()));
    // `jcmd <pid> PerfCounter.print` of the same JVM: java.cls.*, sun.gc.metaspace.*, sun.gc.compressedclassspace.*
    assert_eq!(value(&s, "jvm.class.loaded", &[]), 638.0);
    assert_eq!(value(&s, "jvm.memory.committed", &[(POOL, "metaspace"), ("jvm.memory.type", "non_heap")]), 589_824.0);
    assert_eq!(value(&s, "jvm.memory.limit", &[(POOL, "metaspace")]), 1_140_850_688.0);
    let young = [("jvm.gc.name", "G1 young collection pauses")];
    let runs = value(&s, "jvm.gc.collections", &young);
    assert!(runs > 0.0 && runs <= 45.0, "{runs}");
    assert!(value(&s, "jvm.gc.duration", &young) < 0.05);
}

#[test]
fn broken_perf_files_are_errors_not_panics() {
    let whole = load("jvm/g1-25.hsperf");
    assert!(jvm::parse(b"").is_err());
    assert!(jvm::parse(&[0; 64]).is_err());
    let mut starting = whole.clone();
    starting[7] = 0;
    assert!(jvm::parse(&starting).unwrap_err().contains("starting"));
    let mut old = whole.clone();
    old[5] = 1;
    assert!(jvm::parse(&old).is_err());
    for n in (0..whole.len()).step_by(7) {
        let _ = jvm::parse(&whole[..n]);
    }
    // every byte of the first entries turned hostile
    for at in 8..400 {
        for v in [0x7f, 0xff] {
            let mut b = whole.clone();
            b[at] = v;
            if let Ok(c) = jvm::parse(&b) {
                jvm::from_perf(&c);
            }
        }
    }
}

#[test]
fn jolokia_and_java_exporters_agree() {
    let eden = [(POOL, "G1 Eden Space"), ("jvm.memory.type", "heap")];
    let gc = [("jvm.gc.name", "G1 Young Generation")];
    let j = checked(jvm::from_jolokia(&js("jvm/jolokia.json")).unwrap());
    let m = exporter(Runtime::Java, "jvm/micrometer.txt");
    for s in [&j, &m] {
        assert_eq!(value(s, "jvm.memory.used", &eden), 16_777_216.0);
        assert_eq!(count(s, "jvm.memory.limit", &eden), 0, "-1 is no limit");
        assert_eq!(value(s, "jvm.memory.used", &[(POOL, "Metaspace"), ("jvm.memory.type", "non_heap")]), 4e7);
        assert_eq!(value(s, "krm.runtime.memory.heap", &[]), 24_777_216.0);
        assert_eq!(value(s, "jvm.gc.collections", &gc), 9.0, "causes are summed");
        assert!(close(value(s, "jvm.gc.duration", &gc), 0.07));
        assert_eq!(value(s, "jvm.thread.count", &[]), 42.0);
        assert_eq!(value(s, "jvm.class.count", &[]), 12_000.0);
        assert_eq!(value(s, "jvm.cpu.recent_utilization", &[]), 0.031);
    }
    // the Java client reports areas and pools; the pools win
    let s = exporter(Runtime::Java, "jvm/jmx_exporter.txt");
    assert_eq!(count(&s, "jvm.memory.used", &[]), 1);
    assert_eq!(value(&s, "jvm.memory.used", &[(POOL, "G1 Old Gen"), ("jvm.memory.type", "heap")]), 8e6);
    assert_eq!(value(&s, "jvm.class.loaded", &[]), 12_003.0);

    let e = jvm::from_jolokia(&json!({"status": 403, "error": "denied by policy"})).unwrap_err();
    assert!(e.to_string().contains("denied by policy"), "{e}");
}

// ---------------------------------------------------------------------------------------------------------------
// Node.js, Python, Go, BEAM, Ruby, PHP: recorded answers

#[test]
fn prom_client() {
    let s = exporter(Runtime::Node, "node/prom-client.txt");
    let space = "v8js.heap.space.name";
    assert!(value(&s, "v8js.memory.heap.used", &[(space, "old")]) > 1e6);
    assert!(label_values(&s, "v8js.memory.heap.used", space).contains(&"new".to_string()));
    assert!(value(&s, "nodejs.eventloop.delay.p99", &[]) > 0.0);
    assert!(value(&s, "krm.runtime.memory.heap", &[]) > 1e6);
    assert!(count(&s, "v8js.gc.collections", &[("v8js.gc.type", "minor")]) == 1);
}

#[test]
fn node_inspector_answers() {
    let rec = js("node/inspector.json");
    let mut prev = None;
    let mut read = |i: usize| {
        let c = &rec["calls"][i];
        let v: Value = serde_json::from_str(c[1]["result"]["result"]["value"].as_str().unwrap()).unwrap();
        checked(node::from_inspector(&c[0]["result"], &v, &mut prev))
    };
    let a = read(0);
    assert_eq!(value(&a, "krm.runtime.memory.heap", &[]), 5_510_720.0);
    assert_eq!(value(&a, "v8js.memory.heap.used", &[("v8js.heap.space.name", "old")]), 4_043_704.0);
    assert_eq!(value(&a, "nodejs.active_handles", &[]), 1.0, "the server, not the timer");
    assert_eq!(value(&a, "nodejs.active_requests", &[]), 0.0);
    assert!(value(&a, "nodejs.eventloop.utilization", &[]) < 0.05);
    assert_eq!(count(&a, "nodejs.eventloop.delay.p99", &[]), 0);
    let b = read(1);
    // busy 22.3 ms of 1021.7 since the first read
    let share = value(&b, "nodejs.eventloop.utilization", &[]);
    assert!((share - 0.0218).abs() < 0.0002, "{share}");
    assert!(close(value(&b, "nodejs.eventloop.delay.p99", &[]), 0.016433151));
}

/// The fixed expression only reads, unless the delay histogram was asked for.
#[test]
fn the_inspector_expression_is_read_only() {
    let e = node::expression(false);
    for word in ["globalThis", "monitorEventLoopDelay", "defineProperty", "enable(", "delete ", "eval"] {
        assert!(!e.contains(word), "{word}");
    }
    assert!(node::expression(true).contains("monitorEventLoopDelay"));
}

#[test]
fn python() {
    let s = exporter(Runtime::Python, "python/prometheus_client.txt");
    assert_eq!(label_values(&s, "cpython.gc.collections", "generation"), ["0", "1", "2"]);
    assert_eq!(count(&s, "cpython.gc.collected_objects", &[]), 3);

    let v = js("python/py-spy.json");
    let s = checked(spy::from_py_spy(&v).unwrap());
    assert_eq!(value(&s, "cpython.thread.count", &[]), v.as_array().unwrap().len() as f64);
    assert_eq!(value(&s, "cpython.gil.holders", &[]), 1.0);
    assert!(spy::from_py_spy(&json!({"error": "x"})).is_err());
}

#[test]
fn go_expvar_and_pprof() {
    let v = js("go/expvar.json");
    let s = checked(go::from_expvar(&v).unwrap());
    let mem = |k: &str| v["memstats"][k].as_f64().unwrap();
    assert_eq!(value(&s, "go.memory.heap", &[("state", "alloc")]), mem("HeapAlloc"));
    assert_eq!(value(&s, "go.memory.heap", &[("state", "released")]), mem("HeapReleased"));
    assert_eq!(value(&s, "go.gc.count", &[]), mem("NumGC"));
    let used = value(&s, "go.memory.used", &[("go.memory.type", "stack")])
        + value(&s, "go.memory.used", &[("go.memory.type", "other")]);
    assert_eq!(used, mem("Sys") - mem("HeapReleased"));
    // the recording's pauses are below the Windows clock; the ring holds the newest 256, in any order
    let ring = json!({"memstats": {"NumGC": 4, "PauseNs": [3e6, 1e6, 4e6, 2e6, 0, 0], "PauseTotalNs": 1e7}});
    let p = checked(go::from_expvar(&ring).unwrap());
    let q = |q: &str| value(&p, "go.gc.pause", &[("quantile", q)]);
    assert_eq!([q("0"), q("0.5"), q("0.75"), q("1")], [0.001, 0.003, 0.004, 0.004]);
    assert_eq!(value(&p, "go.gc.pause.duration", &[]), 0.01);
    assert!(go::from_expvar(&json!({"cmdline": []})).unwrap_err().to_string().contains("import expvar"));

    let s = checked(go::from_pprof(&text("go/goroutine.txt")).unwrap());
    assert_eq!(value(&s, "go.goroutine.count", &[]), 9.0);
    assert!(go::from_pprof("<html>").is_err());

    let s = checked(
        exporters::map(
            Runtime::Go,
            promtext::lines(
                "go_goroutines 7\ngo_gc_duration_seconds{quantile=\"0.5\"} 0.0001\ngo_gc_duration_seconds_sum 0.5\n\
                 go_gc_duration_seconds_count 12\ngo_memstats_heap_alloc_bytes 1000\ngo_memstats_sys_bytes 9000\n\
                 go_memstats_heap_released_bytes 2000\ngo_memstats_stack_inuse_bytes 500\ngo_sched_gomaxprocs_threads 8\n",
            ),
        )
        .unwrap(),
    );
    assert_eq!(value(&s, "go.gc.count", &[]), 12.0);
    assert_eq!(value(&s, "go.memory.used", &[("go.memory.type", "other")]), 6500.0);
    assert_eq!(value(&s, "go.processor.limit", &[]), 8.0);
}

#[test]
fn beam_ruby_and_php_exporters() {
    let s = exporter(Runtime::Beam, "beam/prom_ex.txt");
    assert_eq!(value(&s, "beam.memory", &[("type", "processes")]), 3e7);
    assert_eq!(value(&s, "beam.run_queue.length", &[("scheduler", "normal")]), 2.0);
    assert_eq!(value(&s, "beam.process.limit", &[]), 1_048_576.0);
    let s = checked(
        exporters::map(
            Runtime::Beam,
            promtext::lines(
                "erlang_vm_memory_bytes_total{kind=\"system\"} 60\nerlang_vm_memory_bytes_total{kind=\"processes\"} 40\n\
                 erlang_vm_process_count 50\nerlang_vm_statistics_bytes_received_total 9\n",
            ),
        )
        .unwrap(),
    );
    assert_eq!(value(&s, "beam.memory.total", &[]), 100.0);
    assert_eq!(value(&s, "beam.io", &[("direction", "input")]), 9.0);

    let s = exporter(Runtime::Ruby, "ruby/prometheus_exporter.txt");
    assert_eq!(value(&s, "ruby.heap.live_slots", &[]), 490_000.0, "workers are summed");
    assert_eq!(value(&s, "ruby.gc.count", &[]), 220.0, "major and minor");
    let s = checked(spy::from_rbspy(&text("ruby/rbspy.txt")));
    assert_eq!(value(&s, "ruby.thread.stack_depth", &[]), 4.0);
    assert_eq!(value(&checked(spy::from_rbspy("")), "ruby.thread.stack_depth", &[]), 0.0);

    let e = exporter(Runtime::Php, "php/exporter.txt");
    assert!(close(value(&e, "php.opcache.hit_ratio", &[]), 0.9));
    assert_eq!(value(&e, "php.opcache.memory", &[("state", "used")]), 5e7);
    let p = checked(php::from_status(&js("php/status.json")).unwrap());
    for s in [&e, &p] {
        assert_eq!(value(s, "php.fpm.processes", &[("pool", "www"), ("state", "active")]), 6.0);
        assert_eq!(value(s, "php.fpm.accepted_connections", &[]), 18_211.0);
    }
    assert_eq!(value(&p, "php.fpm.max_children_reached", &[]), 2.0);
    assert_eq!(value(&p, "php.fpm.listen_queue.max", &[]), 17.0);
}

#[test]
fn an_unknown_endpoint_says_so() {
    let e = exporters::map(Runtime::Java, promtext::lines("node_load1 0.5\n")).unwrap_err();
    assert!(e.to_string().contains("java runtime metric"), "{e}");
}

// ---------------------------------------------------------------------------------------------------------------
// .NET

#[tokio::test]
async fn eventpipe_of_dotnet_8_and_10() {
    for (file, assemblies) in [("net8", 1.0..20.0), ("net10", 1.0..40.0)] {
        // odd chunks, so objects are cut everywhere
        for chunk in [1 << 20, 61] {
            let (mut runtime, client) = tokio::io::duplex(1 << 16);
            let recorded = load(&format!("dotnet/{file}.session.bin"));
            let fake = tokio::spawn(async move {
                let want = load("dotnet/request.bin");
                let mut got = vec![0; want.len()];
                runtime.read_exact(&mut got).await.unwrap();
                assert_eq!(got, want, "the CollectTracing2 request");
                for part in recorded.chunks(chunk) {
                    runtime.write_all(part).await.unwrap();
                }
            });
            let s = dotnet::Session::start(Box::new(client)).await.unwrap().drain().await.unwrap();
            fake.await.unwrap();
            let s = checked(s);
            let g = |g: &'static str| [("dotnet.gc.heap.generation", g)];
            assert!((1e7..1e9).contains(&value(&s, "dotnet.process.memory.working_set", &[])), "{file}");
            assert!((1e5..1e9).contains(&value(&s, "krm.runtime.memory.heap", &[])), "{file}");
            let (g0, g2) =
                (value(&s, "dotnet.gc.collections", &g("gen0")), value(&s, "dotnet.gc.collections", &g("gen2")));
            assert!(g0 > g2 && g2 > 0.0, "{file}: {g0} {g2}");
            assert!(value(&s, "dotnet.exceptions", &[]) > 0.0, "{file}");
            assert!(value(&s, "dotnet.gc.heap.total_allocated", &[]) > 1e6, "{file}");
            assert!(value(&s, "dotnet.monitor.lock_contentions", &[]) > 0.0, "{file}");
            assert!(value(&s, "dotnet.thread_pool.work_item.count", &[]) > 0.0, "{file}");
            assert!(assemblies.contains(&value(&s, "dotnet.assembly.count", &[])), "{file}");
            assert_eq!(count(&s, "dotnet.gc.last_collection.heap.size", &[]), 5, "{file}");
        }
    }
}

#[test]
fn a_broken_nettrace_stream_ends_the_session() {
    let whole = load("dotnet/net10.session.bin")[28..].to_vec();
    let mut p = runtime::nettrace::Parser::default();
    assert!(!p.feed(&whole).unwrap().is_empty());
    assert!(p.done);
    assert!(runtime::nettrace::Parser::default().feed(b"HTTP/1.1 200").is_err());
    for at in (0..whole.len()).step_by(3) {
        let mut b = whole.clone();
        b[at] ^= 0xff;
        let _ = runtime::nettrace::Parser::default().feed(&b);
    }
}

#[tokio::test]
async fn a_refused_dotnet_session() {
    let (mut runtime, client) = tokio::io::duplex(1024);
    let mut answer = b"DOTNET_IPC_V1\0".to_vec();
    answer.extend([24, 0, 0xff, 0xff, 0, 0]);
    answer.extend(0x8013_1384u32.to_le_bytes());
    runtime.write_all(&answer).await.unwrap();
    let e = dotnet::Session::start(Box::new(client)).await.err().unwrap();
    assert!(e.to_string().contains("0x80131384"), "{e}");
}

#[test]
fn dotnet_counters_of_both_generations() {
    for file in ["net8", "net10"] {
        let s = checked(dotnet::from_dotnet_counters(&js(&format!("dotnet/counters-{file}.json"))).unwrap());
        assert!((1e7..1e9).contains(&value(&s, "dotnet.process.memory.working_set", &[])), "{file}");
        assert_eq!(count(&s, "dotnet.gc.last_collection.heap.size", &[]), 5, "{file}");
        assert!(value(&s, "dotnet.assembly.count", &[]) >= 1.0, "{file}");
        assert!(s.iter().all(|s| semconv::metric(s.metric).unwrap().kind == semconv::Kind::Gauge), "{file}");
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Fakes and the collector

type Routes = HashMap<&'static str, (u16, Vec<u8>)>;

/// A plain HTTP/1.1 server. Returns its base URL and the requests it got.
async fn http_fake(routes: Routes) -> (String, Arc<Mutex<Vec<String>>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = l.accept().await else { return };
            let head = request(&mut s).await;
            let path = head.split(' ').nth(1).unwrap_or("").to_string();
            log.lock().unwrap().push(head);
            let (status, body) = routes.get(path.as_str()).cloned().unwrap_or((404, vec![]));
            let head = format!("HTTP/1.1 {status} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            let _ = s.write_all(head.as_bytes()).await;
            let _ = s.write_all(&body).await;
        }
    });
    (url, seen)
}

/// The head of a request, and its body when it has one.
async fn request(s: &mut TcpStream) -> String {
    let mut buf = Vec::new();
    while !buf.ends_with(b"\r\n\r\n") {
        match s.read_u8().await {
            Ok(b) => buf.push(b),
            Err(_) => return String::new(),
        }
    }
    let head = String::from_utf8(buf).unwrap();
    let len = head.lines().find_map(|l| l.to_lowercase().strip_prefix("content-length:")?.trim().parse().ok());
    let mut body = vec![0; len.unwrap_or(0)];
    s.read_exact(&mut body).await.unwrap();
    head + &String::from_utf8(body).unwrap()
}

/// Recorded processes; CPU time grows by a second per listing.
struct Fake {
    procs: Vec<Proc>,
    service: Option<String>,
}

impl ProcSource for Fake {
    fn list(&mut self) -> Result<Vec<Proc>, CollectError> {
        for p in &mut self.procs {
            p.cpu_s += 1.0;
        }
        Ok(self.procs.clone())
    }
    fn details(&mut self, pids: &[u32]) -> HashMap<u32, Detail> {
        let d = Detail { threads: Some(5), fds: Some(20), service_name: self.service.clone(), tmpdir: None };
        pids.iter().map(|p| (*p, d.clone())).collect()
    }
}

fn proc(pid: u32, parent: Option<u32>, exe: &str) -> Proc {
    Proc {
        pid,
        parent,
        start: 1,
        name: exe.rsplit('/').next().unwrap().into(),
        exe: Some(exe.into()),
        cmdline: vec![exe.into()],
        rss: 1000,
        uptime_s: 60.0,
        ..Proc::default()
    }
}

struct Run {
    c: RuntimesCollector,
    due: Due,
    stats: Arc<Stats>,
}

/// The collector for `targets`. It has a runtime of its own, so tests call it from a blocking thread.
fn collector(targets: Value, procs: Vec<Proc>) -> Run {
    let rc = resolved("runtimes", json!({"runtimes": targets, "collectors": {"runtimes": {"interval": "1s"}}}));
    let stats = Arc::new(Stats::default());
    let source = Fake { procs, service: Some("shop".into()) };
    let c = RuntimesCollector::with_source(&rc, Path::new("/"), stats.clone(), Box::new(source));
    Run { c, due: Due::all_of(&rc), stats }
}

impl Run {
    async fn collect(mut self) -> (Self, Vec<Sample>, Result<(), CollectError>) {
        tokio::task::spawn_blocking(move || {
            let mut out = Vec::new();
            let r = self.c.collect(&self.due, &mut out);
            checked(Reading { samples: out.clone() });
            (self, out, r)
        })
        .await
        .unwrap()
    }
}

#[tokio::test]
async fn an_endpoint_target_with_its_process() {
    let (url, seen) = http_fake(HashMap::from([
        ("/debug/vars", (200, load("go/expvar.json"))),
        ("/debug/pprof/goroutine?debug=1", (200, load("go/goroutine.txt"))),
    ]))
    .await;
    let target = json!([{"name": "api", "runtime": "go", "match": {"exe": "api"}, "endpoint": url,
        "auth": {"username": "krm", "password": "pw"}, "headers": {"x-env": "prod"}}]);
    let run = collector(target, vec![proc(10, None, "/opt/api"), proc(11, None, "/opt/other")]);
    let (run, s, r) = run.collect().await;
    r.unwrap();
    let ids = [("target", "api"), ("runtime", "go"), ("process.pid", "10"), ("service.name", "shop")];
    assert_eq!(value(&s, "go.goroutine.count", &ids), 9.0, "pprof adds what expvar does not know");
    assert!(value(&s, "go.memory.heap", &[ids[0], ids[2], ("state", "alloc")]) > 0.0);
    assert_eq!(value(&s, "krm.runtime.up", &[("target", "api")]), 1.0);
    assert_eq!(value(&s, "krm.runtime.thread.count", &ids), 5.0);
    assert_eq!(value(&s, "krm.runtime.open_file_descriptor.count", &ids), 20.0);
    assert_eq!(count(&s, "krm.runtime.cpu.utilization", &[]), 0, "a share needs two readings");
    for q in seen.lock().unwrap().iter() {
        assert!(q.to_lowercase().contains("authorization: basic a3jtonb3") && q.contains("x-env: prod"), "{q}");
    }
    tokio::time::sleep(Duration::from_millis(950)).await;
    let (_, s, _) = run.collect().await;
    assert!(value(&s, "krm.runtime.cpu.utilization", &ids) > 0.0);
}

#[tokio::test]
async fn auto_moves_on_and_problems_say_what_to_do() {
    let (url, _) = http_fake(HashMap::from([("/metrics", (200, load("jvm/micrometer.txt")))])).await;
    let (locked, _) = http_fake(HashMap::from([("/metrics", (401, vec![]))])).await;
    let run = collector(
        json!([
            // no perf-data file and no Jolokia: the third method answers
            {"name": "java", "runtime": "java", "match": {"exe": "java"}, "endpoint": url},
            {"name": "locked", "runtime": "python", "endpoint": locked},
        ]),
        vec![proc(3_999_999_001, None, "/usr/bin/java")],
    );
    let (_, s, r) = run.collect().await;
    assert_eq!(value(&s, "jvm.thread.count", &[("target", "java")]), 42.0);
    assert_eq!(value(&s, "krm.runtime.up", &[("target", "java")]), 1.0);
    assert_eq!(value(&s, "krm.runtime.up", &[("target", "locked")]), 0.0);
    let e = r.unwrap_err().to_string();
    assert!(e.contains("\"locked\"") && e.contains("set the target's auth"), "{e}");

    // only the OS knows this one: basics, and the thread count under the runtime's name
    let run = collector(
        json!([{"name": "w", "runtime": "python", "match": {"exe": "python*"}}]),
        vec![proc(5, None, "/usr/bin/python3.13"), proc(6, None, "/usr/bin/python3.13")],
    );
    let (_, s, r) = run.collect().await;
    r.unwrap();
    assert_eq!(value(&s, "cpython.thread.count", &[("process.pid", "6")]), 5.0);
    assert_eq!(value(&s, "krm.runtime.up", &[]), 1.0);

    let gone = json!([{"name": "gone", "runtime": "node", "match": {"exe": "node"}}]);
    let (_, s, r) = collector(gone, vec![]).collect().await;
    assert_eq!(value(&s, "krm.runtime.up", &[]), 0.0);
    assert!(r.unwrap_err().to_string().contains("no process matches"));
}

#[tokio::test]
async fn a_secret_that_is_not_set_stops_the_request() {
    let (url, seen) = http_fake(HashMap::new()).await;
    let t = json!([{"name": "a", "runtime": "go", "endpoint": url, "auth": {"bearer_token": "vault:go-metrics"}}]);
    let (_, _, r) = collector(t, vec![]).collect().await;
    let e = r.unwrap_err().to_string();
    assert!(e.contains("\"go-metrics\" is not set"), "{e}");
    assert!(seen.lock().unwrap().is_empty(), "the reference is never sent");
}

#[tokio::test]
async fn a_slow_target_holds_up_nobody() {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    let (answer, told) = tokio::sync::oneshot::channel::<()>();
    tokio::spawn(async move {
        let (mut s, _) = l.accept().await.unwrap();
        request(&mut s).await;
        told.await.unwrap();
        let body = load("go/expvar.json");
        let head = format!("HTTP/1.1 200 X\r\nContent-Length: {}\r\n\r\n", body.len());
        s.write_all(head.as_bytes()).await.unwrap();
        s.write_all(&body).await.unwrap();
    });
    // the 1 s target gives every run less time than the other one's timeout
    let t = json!([
        {"name": "slow", "runtime": "go", "method": "expvar", "endpoint": url, "interval": "30s", "timeout": "30s"},
        {"name": "fast", "runtime": "python", "pid": 5, "interval": "1s"},
    ]);
    let (mut run, s, r) = collector(t, vec![proc(5, None, "/usr/bin/python3")]).collect().await;
    r.unwrap();
    assert_eq!(value(&s, "krm.runtime.up", &[("target", "fast")]), 1.0);
    assert_eq!(count(&s, "krm.runtime.up", &[("target", "slow")]), 0, "still reading, not down");

    answer.send(()).unwrap();
    let all = std::mem::replace(&mut run.due, Due::from_names(["krm.runtime.up"]));
    let mut up = None;
    for _ in 0..200 {
        let (next, s, r) = run.collect().await;
        r.unwrap();
        run = next;
        up = s.iter().find(|s| s.labels.contains(&("target".into(), "slow".into()))).map(|s| s.value);
        if up.is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(up, Some(1.0));
    // what was not due when the answer came goes out when it is, once
    run.due = all;
    let (run, s, _) = run.collect().await;
    assert!(value(&s, "go.memory.heap", &[("target", "slow"), ("state", "alloc")]) > 0.0);
    let (_, s, _) = run.collect().await;
    assert_eq!(count(&s, "go.memory.heap", &[]), 0);
}

#[tokio::test]
async fn an_answer_over_the_limit_names_the_option() {
    let (url, _) = http_fake(HashMap::from([("/metrics", (200, vec![b'#'; 2000]))])).await;
    let t = json!([{"name": "a", "runtime": "python", "endpoint": url, "options": {"max_body_bytes": 1024}}]);
    let (_, _, r) = collector(t, vec![]).collect().await;
    let e = r.unwrap_err().to_string();
    assert!(e.contains("more than 1024 bytes: raise options.max_body_bytes"), "{e}");
}

#[tokio::test]
async fn a_java_process_is_read_from_its_perf_file() {
    let tmp = if cfg!(windows) { std::env::temp_dir() } else { "/tmp".into() };
    let pid = 3_900_000_000 + std::process::id() % 1_000_000;
    let dir = tmp.join(format!("hsperfdata_krmtest{pid}"));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join(pid.to_string()), load("jvm/zgc-25.hsperf")).unwrap();
    let t = json!([{"name": "app", "runtime": "java", "pid": pid, "service_name": "checkout"}]);
    // named by nothing but its perf-data file
    let run = collector(t, vec![proc(pid, None, "/opt/app/launcher")]);
    let (run, s, r) = run.collect().await;
    std::fs::remove_dir_all(&dir).unwrap();
    r.unwrap();
    let pid = pid.to_string();
    let ids = [("process.pid", pid.as_str()), ("service.name", "checkout")];
    assert_eq!(value(&s, "jvm.thread.count", &ids), 8.0);
    let found = runtime::inventory(&run.stats);
    assert_eq!(found.len(), 1, "{found:?}");
    assert_eq!((&found[0]["runtime"], found[0]["version"].as_str().map(|v| &v[..2])), (&json!("java"), Some("25")));
}

#[tokio::test]
async fn a_php_pool_is_one_process() {
    // FastCGI: checks the request, answers in two records with padding
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let fake = tokio::spawn(async move {
        let (mut s, _) = l.accept().await.unwrap();
        let mut params = Vec::new();
        loop {
            let mut h = [0u8; 8];
            s.read_exact(&mut h).await.unwrap();
            assert_eq!((h[0], h[3]), (1, 1));
            let mut body = vec![0; usize::from(u16::from_be_bytes([h[4], h[5]])) + usize::from(h[6])];
            s.read_exact(&mut body).await.unwrap();
            match h[1] {
                1 => assert_eq!(body, [0, 1, 0, 0, 0, 0, 0, 0]),
                4 => params.extend(body),
                5 => break,
                t => panic!("record {t}"),
            }
        }
        let mut answer = b"X-Powered-By: PHP\r\nContent-Type: application/json\r\n\r\n".to_vec();
        answer.extend(load("php/status.json"));
        let (a, b) = answer.split_at(70);
        for part in [a, b] {
            let [hi, lo] = (part.len() as u16).to_be_bytes();
            s.write_all(&[1, 6, 0, 1, hi, lo, 3, 0]).await.unwrap();
            s.write_all(part).await.unwrap();
            s.write_all(&[0; 3]).await.unwrap();
        }
        s.write_all(&[1, 3, 0, 1, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).await.unwrap();
        let mut out = HashMap::new();
        let mut at = 0;
        while at < params.len() {
            let (k, v) = (params[at] as usize, params[at + 1] as usize);
            let str = |from: usize, n: usize| String::from_utf8(params[from..from + n].to_vec()).unwrap();
            out.insert(str(at + 2, k), str(at + 2 + k, v));
            at += 2 + k + v;
        }
        out
    });
    let t = json!([{"name": "www", "runtime": "php", "match": {"exe": "php-fpm*"}, "endpoint": format!("fcgi://{addr}"),
        "options": {"status_path": "/fpm-status"}}]);
    let fpm = "/usr/sbin/php-fpm8.4";
    let run = collector(t, vec![proc(20, Some(1), fpm), proc(21, Some(20), fpm), proc(22, Some(20), fpm)]);
    let (_, s, r) = run.collect().await;
    r.unwrap();
    let params = fake.await.unwrap();
    assert_eq!((params["SCRIPT_NAME"].as_str(), params["QUERY_STRING"].as_str()), ("/fpm-status", "json"));
    assert_eq!(value(&s, "php.fpm.processes", &[("state", "idle"), ("process.pid", "20")]), 4.0);
    assert_eq!(value(&s, "krm.runtime.process.count", &[("process.pid", "20")]), 3.0);
    assert_eq!(value(&s, "krm.runtime.memory.usage", &[]), 3000.0);
    assert_eq!(value(&s, "krm.runtime.thread.count", &[]), 15.0);
}

/// Speaks the inspector's HTTP and WebSocket sides with the recorded answers, and keeps the methods it was asked.
async fn inspector_fake() -> (String, Arc<Mutex<Vec<String>>>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap().to_string();
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    let rec = js("node/inspector.json");
    tokio::spawn(async move {
        loop {
            let (mut s, _) = l.accept().await.unwrap();
            let head = request(&mut s).await;
            if head.starts_with("GET /json/list ") {
                let body = rec["list"].to_string();
                let head = format!("HTTP/1.0 200 OK\r\nContent-Length: {}\r\n\r\n", body.len());
                s.write_all((head + &body).as_bytes()).await.unwrap();
                continue;
            }
            assert!(head.starts_with(&format!("GET /{} ", rec["list"][0]["id"].as_str().unwrap())), "{head}");
            s.write_all(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n").await.unwrap();
            for i in 0..2 {
                let (_, b) = (s.read_u8().await.unwrap(), s.read_u8().await.unwrap());
                assert!(b & 0x80 != 0, "client frames are masked");
                let len = if b & 0x7f == 126 { s.read_u16().await.unwrap() } else { u16::from(b & 0x7f) };
                let mut body = vec![0; usize::from(len) + 4];
                s.read_exact(&mut body).await.unwrap();
                let (mask, data) = body.split_at(4);
                let data: Vec<u8> = data.iter().zip(mask.iter().cycle()).map(|(a, m)| a ^ m).collect();
                let req: Value = serde_json::from_slice(&data).unwrap();
                log.lock().unwrap().push(req["method"].as_str().unwrap().to_string());
                // a ping and an event first
                s.write_all(&[0x89, 0]).await.unwrap();
                let event = br#"{"method":"Runtime.executionContextCreated","params":{}}"#;
                s.write_all(&[0x81, event.len() as u8]).await.unwrap();
                s.write_all(event).await.unwrap();
                let answer = rec["calls"][0][i].to_string();
                // in two fragments
                let (a, b) = answer.as_bytes().split_at(20);
                s.write_all(&[0x01, 20]).await.unwrap();
                s.write_all(a).await.unwrap();
                s.write_all(&[0x80, 126]).await.unwrap();
                s.write_all(&(b.len() as u16).to_be_bytes()).await.unwrap();
                s.write_all(b).await.unwrap();
                // its pong: opcode, length, mask
                let mut pong = [0; 6];
                s.read_exact(&mut pong).await.unwrap();
                assert_eq!(pong[..2], [0x8a, 0x80]);
            }
        }
    });
    (addr, seen)
}

#[tokio::test]
async fn the_inspector_is_only_asked_to_read() {
    let (addr, seen) = inspector_fake().await;
    let s = checked(node::inspector(&addr, None, false, &mut None).await.unwrap());
    assert_eq!(value(&s, "krm.runtime.memory.heap", &[]), 5_510_720.0);
    assert_eq!(*seen.lock().unwrap(), ["Runtime.getHeapUsage", "Runtime.evaluate"]);
    let e = node::inspector(&addr, Some(7), false, &mut None).await.unwrap_err().to_string();
    assert!(e.contains("not 7"), "{e}");

    // a node process without --inspect is left alone
    let t = json!([{"name": "n", "runtime": "node", "match": {"exe": "node"}}]);
    let (_, s, r) = collector(t, vec![proc(30, None, "/usr/bin/node")]).collect().await;
    r.unwrap();
    assert_eq!(count(&s, "v8js.memory.heap.used", &[]), 0);
    // and one that opened it is read
    let t = json!([{"name": "n", "runtime": "node", "match": {"exe": "node"}, "method": "inspector"}]);
    let mut p = proc(30_232, None, "/usr/bin/node");
    p.cmdline.push(format!("--inspect={addr}"));
    let (_, s, r) = collector(t, vec![p]).collect().await;
    r.unwrap();
    assert!(value(&s, "v8js.memory.heap.used", &[("v8js.heap.space.name", "old"), ("process.pid", "30232")]) > 0.0);
}

#[tokio::test]
async fn no_signal_goes_to_a_process_that_is_not_node() {
    // this test's own pid: a signal would end it
    let me = std::process::id();
    let t = json!([{"name": "n", "runtime": "node", "pid": me, "method": "inspector",
        "options": {"allow_inspector_signal": true}}]);
    let (_, _, r) = collector(t, vec![proc(me, None, "/usr/bin/nginx")]).collect().await;
    let e = r.unwrap_err().to_string();
    assert!(e.contains("no signal was sent"), "{e}");
}

#[tokio::test]
async fn a_sampler_runs_in_the_background() {
    let printed = fixture("runtimes/python/py-spy.json");
    // stands in for py-spy: prints the recording whatever its arguments
    let dir = std::env::temp_dir().join(format!("krm-spy-{}", krm::proto::random_u64()));
    std::fs::create_dir_all(&dir).unwrap();
    #[cfg(windows)]
    let fake = {
        let f = dir.join("py-spy.cmd");
        std::fs::write(&f, format!("@type \"{}\"\r\n", printed.display()).replace('/', "\\")).unwrap();
        f
    };
    #[cfg(unix)]
    let fake = {
        use std::os::unix::fs::PermissionsExt;
        let f = dir.join("py-spy");
        std::fs::write(&f, format!("#!/bin/sh\ncat '{}'\n", printed.display())).unwrap();
        std::fs::set_permissions(&f, std::fs::Permissions::from_mode(0o755)).unwrap();
        f
    };
    let t = json!([{"name": "w", "runtime": "python", "pid": 5, "options": {"py_spy_path": fake}}]);
    let mut run = collector(t, vec![proc(5, None, "/usr/bin/python3")]);
    let mut seen = 0;
    for _ in 0..8 {
        let (next, s, r) = run.collect().await;
        r.unwrap();
        seen += count(&s, "cpython.gil.holders", &[]);
        run = next;
        tokio::time::sleep(Duration::from_millis(950)).await;
    }
    std::fs::remove_dir_all(&dir).unwrap();
    assert_eq!(seen, 1, "one sample per minute, sent once");
}

#[test]
fn targets_set_the_pace() {
    let rc = |v: Value| resolved("runtimes", v);
    // detection only
    assert_eq!(rc(json!({})).tick, krm::config::Dur::mins(1));
    assert!(!rc(json!({"collectors": {"runtimes": {"detect": false}}})).enabled);
    let two = json!({"runtimes": [{"name": "a", "runtime": "go", "pid": 1, "interval": "5s"},
        {"name": "b", "runtime": "go", "pid": 2}]});
    assert_eq!(rc(two).tick, krm::config::Dur::secs(5));
}

// ---------------------------------------------------------------------------------------------------------------
// BEAM

/// Ends the node even when an assertion fails first.
struct Erl(std::process::Child);
impl Drop for Erl {
    fn drop(&mut self) {
        // the Windows launcher starts the emulator as a child of its own
        #[cfg(windows)]
        let _ = std::process::Command::new("taskkill").args(["/T", "/F", "/PID", &self.0.id().to_string()]).output();
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

type Lines = Arc<Mutex<Vec<String>>>;

/// An `erl` node on a port of its own, whose `rex` is a proxy printing every call; `None` without `erl`.
fn erl(cookie: &str) -> Option<(Erl, u16, Lines)> {
    use std::io::BufRead;
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let program = std::env::var("KRM_ERL").unwrap_or_else(|_| "erl".into());
    let code: String =
        text("beam/rex_proxy.erl").lines().filter(|l| !l.starts_with("%%")).collect::<Vec<_>>().join(" ");
    let port_s = port.to_string();
    let child = std::process::Command::new(program)
        .args(["-noinput", "-name", "krmtest@127.0.0.1", "-setcookie", cookie, "-start_epmd", "false"])
        .args(["-erl_epmd_port", &port_s, "-eval", &code])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .ok()?;
    let mut node = Erl(child);
    let out = node.0.stdout.take().unwrap();
    let lines = Arc::new(Mutex::new(Vec::new()));
    let log = lines.clone();
    std::thread::spawn(move || {
        for l in std::io::BufReader::new(out).lines().map_while(Result::ok) {
            log.lock().unwrap().push(l.trim().to_string());
        }
    });
    for _ in 0..200 {
        if lines.lock().unwrap().iter().any(|l| l == "READY") {
            return Some((node, port, lines));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("erl did not start: {:?}", lines.lock().unwrap());
}

/// The calls 26 §6.2 allows.
fn allowed(call: &str) -> bool {
    let info = |k: &str| {
        let of = ["process", "port", "atom", "ets"]
            .iter()
            .any(|t| k == format!("[{t}_count]") || k == format!("[{t}_limit]"));
        of || k == "[schedulers_online]"
    };
    match call.splitn(4, ' ').collect::<Vec<_>>()[..] {
        ["CALL", "block_call", "erlang:system_flag", "[scheduler_wall_time,true]"] => true,
        ["CALL", "call", "erlang:memory", "[]"] | ["CALL", "call", "ets:all", "[]"] => true,
        ["CALL", "call", "erlang:statistics", k] => {
            ["[run_queue_lengths]", "[scheduler_wall_time]", "[reductions]", "[garbage_collection]", "[io]"]
                .contains(&k)
        }
        ["CALL", "call", "erlang:system_info", k] => info(k),
        ["CALL", "call", "ets:info", a] => a.ends_with(",memory]") || a.ends_with(",name]"),
        _ => false,
    }
}

/// epmd for one node: answers `PORT_PLEASE2_REQ`.
async fn epmd_fake(port: u16) -> u16 {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let at = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        loop {
            let (mut s, _) = l.accept().await.unwrap();
            let mut req = vec![0; usize::from(s.read_u16().await.unwrap())];
            s.read_exact(&mut req).await.unwrap();
            let mut answer = vec![119, u8::from(req != b"zkrmtest")];
            if answer[1] == 0 {
                answer.extend(port.to_be_bytes());
                answer.extend([77, 0, 0, 6, 0, 5, 0, 7]);
                answer.extend(b"krmtest\0\0");
            }
            s.write_all(&answer).await.unwrap();
        }
    });
    at
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn beam_attach_uses_only_the_allowlist() {
    let Some((_node, port, lines)) = tokio::task::spawn_blocking(|| erl("krm-cookie")).await.unwrap() else {
        assert!(std::env::var_os("KRM_ERL").is_none(), "KRM_ERL does not start: is it the path of erl?");
        eprintln!("skipped: erl is not installed (set KRM_ERL to its path)");
        return;
    };
    let epmd = epmd_fake(port).await;
    let target = |options: Value| {
        json!([{"name": "node", "runtime": "beam", "timeout": "10s", "interval": "20s",
        "options": options}])
    };
    let t = target(json!({"node": "krmtest@127.0.0.1", "cookie": "krm-cookie", "epmd_port": epmd,
        "allow_scheduler_wall_time": true, "ets_top": 3}));
    let mut n = runtime::beam::Node::default();
    let options = serde_json::from_value::<Vec<RuntimeTarget>>(t).unwrap().remove(0).options;
    let first = checked(n.read(&options).await.unwrap());
    assert!(value(&first, "beam.memory.total", &[]) > 1e6);
    assert!(value(&first, "beam.memory", &[("type", "processes")]) > 1e5);
    assert!(value(&first, "beam.process.count", &[]) > 10.0);
    assert!(value(&first, "beam.process.limit", &[]) > 1e5);
    assert!(value(&first, "beam.atom.count", &[]) > 1e3);
    assert!(value(&first, "beam.reductions", &[]) > 0.0);
    assert!(value(&first, "beam.gc.count", &[]) > 0.0);
    assert!(count(&first, "beam.run_queue.length", &[]) >= 1);
    assert_eq!(count(&first, "beam.io", &[]), 2);
    assert_eq!(count(&first, "beam.ets.table.memory", &[]), 3);
    assert!(value(&first, "beam.ets.table.memory", &[("table", "krm_big_table")]) > 1e6);
    assert_eq!(count(&first, "beam.scheduler.utilization", &[]), 0, "a share needs two readings");
    tokio::time::sleep(Duration::from_millis(300)).await;
    let second = checked(n.read(&options).await.unwrap());
    let schedulers = value(&second, "beam.scheduler.count", &[]);
    assert_eq!(count(&second, "beam.scheduler.utilization", &[]) as f64, schedulers);
    assert!(value(&second, "beam.gc.count", &[]) >= value(&first, "beam.gc.count", &[]));

    let printed = lines.lock().unwrap().clone();
    // anything else is the node's own logging
    let calls: Vec<String> =
        printed.into_iter().filter(|l| l.starts_with("CALL ") || l.starts_with("OTHER ")).collect();
    assert!(calls.len() > 30, "{calls:?}");
    for c in &calls {
        assert!(allowed(c), "not on the allowlist: {c}");
    }
    assert_eq!(calls.iter().filter(|c| c.contains("system_flag")).count(), 1);

    // without the opt-in the flag is never touched
    let plain = target(json!({"node": "krmtest@127.0.0.1", "cookie": "krm-cookie", "dist_port": port, "ets_top": 0}));
    let before = lines.lock().unwrap().len();
    let (_, s, r) = collector(plain, vec![]).collect().await;
    r.unwrap();
    assert_eq!(value(&s, "krm.runtime.up", &[]), 1.0);
    tokio::time::sleep(Duration::from_millis(200)).await;
    let new = lines.lock().unwrap()[before..].join("\n");
    assert!(!new.contains("wall_time") && !new.contains("ets:"), "{new}");

    let wrong = target(json!({"node": "krmtest@127.0.0.1", "cookie": "guess", "dist_port": port}));
    let (_, s, r) = collector(wrong, vec![]).collect().await;
    assert_eq!(value(&s, "krm.runtime.up", &[]), 0.0);
    let e = r.unwrap_err();
    assert!(matches!(&e, CollectError::PermissionDenied(m) if m.contains("cookie") && !m.contains("guess")), "{e}");
    let lost = target(json!({"node": "nobody@127.0.0.1", "cookie": "c", "epmd_port": epmd}));
    let (_, _, r) = collector(lost, vec![]).collect().await;
    assert!(r.unwrap_err().to_string().contains("knows no node \"nobody\""));
}
