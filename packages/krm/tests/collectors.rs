//! Processes, watches, containers, GPUs, batteries, services and TCP (#547) on recorded trees, a fake Docker Engine API
//! and recorded readings (26 §20). Runs on every OS.

mod common;

use std::collections::{BTreeMap, HashMap};
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::path::Path;
use std::sync::{Arc, Mutex};

use common::*;
use krm::collect::host::*;
use krm::collect::linux::LinuxHost;
use krm::collect::selfmon::Stats;
use krm::collect::{self, CollectError, Collector, Due, Host, Sample};
use krm::config::ServerConfig;
use krm::scheduler::Pipeline;
use serde_json::{Value, json};

fn linux(root: &Path) -> LinuxHost {
    LinuxHost::new(root, Box::new(|_| Err(CollectError::Unavailable("not recorded".into()))))
}

struct Run {
    c: Box<dyn Collector>,
    due: Due,
    stats: Arc<Stats>,
}

impl Run {
    fn new(name: &str, options: Value, host: Arc<dyn Host>) -> Self {
        let rc = resolved(name, json!({"collectors": {name: options}}));
        let stats = Arc::new(Stats::default());
        Self { c: collect::build(&rc, host, stats.clone()), due: Due::all_of(&rc), stats }
    }

    fn result(&mut self) -> (Vec<Sample>, Result<(), CollectError>) {
        let mut out = Vec::new();
        let r = self.c.collect(&self.due, &mut out);
        check_catalog(&out);
        (out, r)
    }

    fn samples(&mut self) -> Vec<Sample> {
        let (out, r) = self.result();
        r.unwrap();
        out
    }
}

// ------------------------------------------------------------------------------------------------- processes

#[test]
fn top_processes_by_cpu_and_memory() {
    let root = tree("server.t0");
    let mut run = Run::new("processes", json!({"top_n": 2, "cmdline": "redacted"}), Arc::new(linux(&root)));
    let s = run.samples();
    for (state, n) in [("running", 1.0), ("sleeping", 4.0), ("idle", 1.0), ("zombie", 1.0), ("blocked", 1.0)] {
        assert_eq!(value(&s, "system.process.count", &[("state", state)]), n, "{state}");
    }
    assert_eq!(value(&s, "system.process.count", &[("state", "stopped")]), 0.0);
    // no CPU shares yet: the two largest by memory, KRM itself left out
    assert_eq!(count(&s, "process.cpu.utilization", &[]), 0);
    assert_eq!(label_values(&s, "process.memory.usage", "process.name"), ["node", "postgres"]);

    apply_tree(&root, "server.t1");
    let s = run.samples();
    let node = [("process.pid", "900"), ("process.name", "node"), ("process.owner", "alice")];
    assert!(close(value(&s, "process.cpu.utilization", &node), 0.25), "5 s of 2 CPUs over 10 s");
    assert!(close(value(&s, "process.cpu.utilization", &[("process.name", "postgres")]), 0.05));
    assert_eq!(count(&s, "process.cpu.utilization", &[]), 2, "a process seen for the first time waits a run");
    assert_eq!(value(&s, "process.cpu.time", &node), 15.0);
    assert_eq!(value(&s, "process.memory.usage", &node), 80_000.0 * 4096.0);
    assert_eq!(value(&s, "process.memory.virtual", &node), 1.2e9);
    assert_eq!(value(&s, "process.thread.count", &node), 11.0);
    assert_eq!(value(&s, "process.open_file_descriptor.count", &node), 7.0);
    assert_eq!(value(&s, "process.disk.io", &[node[0], ("direction", "read")]), 900.0);
    assert_eq!(value(&s, "process.uptime", &node), 9_810.0);
    assert_eq!(value(&s, "krm.process.state", &[node[0], ("state", "running")]), 1.0);
    let line = "/usr/local/bin/node server.js --db-password=*** --port 8080";
    let info = [node[0], ("process.executable.path", "/usr/local/bin/node"), ("process.command_line", line)];
    assert_eq!(value(&s, "process.info", &info), 1.0);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn process_filters_and_command_lines_off_by_default() {
    let root = tree("server.t0");
    let host: Arc<dyn Host> = Arc::new(linux(&root));
    let names = |options: Value| {
        label_values(&Run::new("processes", options, host.clone()).samples(), "process.uptime", "process.name")
    };
    let all = names(json!({}));
    assert!(all.contains(&"very-long-process-name".to_string()), "the kernel cuts names at 15 bytes: {all:?}");
    assert!(!all.contains(&"krm".to_string()));
    assert_eq!(names(json!({"filters": {"users": {"include": ["postgres"]}}})), ["postgres"]);
    assert_eq!(names(json!({"filters": {"exes": {"include": ["/usr/local/bin/*"]}}})), ["node"]);
    assert_eq!(names(json!({"filters": {"cmdlines": {"include": ["/.*--port 8080/"]}}})), ["node"]);
    assert!(names(json!({"filters": {"processes": {"exclude": []}}})).contains(&"krm".to_string()));

    let s = Run::new("processes", json!({}), host.clone()).samples();
    assert!(s.iter().all(|s| s.labels.iter().all(|(k, _)| k != "process.command_line")));
    let s = Run::new("processes", json!({"cmdline": "full"}), host).samples();
    assert!(label_values(&s, "process.info", "process.command_line").iter().any(|l| l.contains("hunter2")));
    std::fs::remove_dir_all(root).unwrap();
}

/// The kernel cuts a name at 15 bytes, here inside its eighth character, and a user can put any bytes into it.
#[test]
fn processes_with_names_that_are_not_utf8() {
    let root = tree("server.t0");
    let stat = std::fs::read_to_string(root.join("proc/900/stat")).unwrap();
    let write = |pid: &str, name: &[u8], cmdline: &str| {
        let dir = root.join("proc").join(pid);
        std::fs::create_dir_all(&dir).unwrap();
        let fields = &stat[stat.rfind(')').unwrap()..];
        std::fs::write(dir.join("stat"), [pid.as_bytes(), b" (", name, fields.as_bytes()].concat()).unwrap();
        std::fs::write(dir.join("status"), [&b"Name:\t"[..], name, b"\nUid:\t0\t0\t0\t0\n"].concat()).unwrap();
        std::fs::write(dir.join("cmdline"), cmdline).unwrap();
    };
    write("901", &"сервисов".as_bytes()[..15], "/opt/сервисов\0");
    write("902", b"\xff\xfe", "");
    let host: Arc<dyn Host> = Arc::new(linux(&root));
    let s = Run::new("processes", json!({}), host.clone()).samples();
    let owner = ("process.owner", "root");
    assert_eq!(count(&s, "process.uptime", &[("process.pid", "901"), ("process.name", "сервисов"), owner]), 1);
    assert_eq!(count(&s, "process.uptime", &[("process.pid", "902"), owner]), 1);
    let s =
        Run::new("process_watch", json!({"watches": [{"name": "w", "match": {"name": "сервисов"}}]}), host).samples();
    assert_eq!(value(&s, "krm.watch.up", &[]), 1.0);
    std::fs::remove_dir_all(root).unwrap();
}

/// A host whose per-process details need a grant.
struct Denied(LinuxHost);

impl Host for Denied {
    fn processes(&self, want: ProcWant) -> R<ProcTable> {
        self.0.processes(want)
    }
    fn process_detail(&self, _: &mut Proc) -> R<()> {
        Err(CollectError::PermissionDenied("krm service install --cap CAP_SYS_PTRACE".into()))
    }
    fn read_file(&self, _: &str) -> R<String> {
        Err(CollectError::PermissionDenied("Permission denied (os error 13)".into()))
    }
    fn cpu(&self) -> R<CpuStat> {
        self.0.cpu()
    }
    fn memory(&self) -> R<MemStat> {
        self.0.memory()
    }
    fn mounts(&self) -> R<Vec<Mount>> {
        self.0.mounts()
    }
    fn fs_usage(&self, m: &Mount) -> R<FsUsage> {
        self.0.fs_usage(m)
    }
    fn disk_io(&self) -> R<Vec<DiskIo>> {
        self.0.disk_io()
    }
    fn net_io(&self) -> R<Vec<NetIo>> {
        self.0.net_io()
    }
    fn uptime(&self) -> R<Uptime> {
        self.0.uptime()
    }
    fn temperatures(&self) -> R<Vec<Temp>> {
        self.0.temperatures()
    }
    fn fds(&self) -> R<Fds> {
        self.0.fds()
    }
}

#[test]
fn a_missing_grant_is_reported_and_the_rest_still_sent() {
    let root = tree("server.t0");
    let host: Arc<dyn Host> = Arc::new(Denied(linux(&root)));
    let (s, r) = Run::new("processes", json!({}), host.clone()).result();
    assert!(matches!(r, Err(CollectError::PermissionDenied(m)) if m.contains("CAP_SYS_PTRACE")));
    assert!(count(&s, "process.memory.usage", &[]) > 0);
    assert_eq!(count(&s, "process.open_file_descriptor.count", &[]), 0);

    let watches = json!({"watches": [
        {"name": "by-file", "match": {"pidfile": "/run/postgresql/17-main.pid"}},
        {"name": "db", "match": {"name": "postgres"}}]});
    let (s, r) = Run::new("process_watch", watches, host).result();
    assert_eq!(count(&s, "krm.watch.up", &[("watch", "by-file")]), 0, "unknown is not down");
    assert_eq!(value(&s, "krm.watch.up", &[("watch", "db")]), 1.0);
    assert!(matches!(r, Err(CollectError::PermissionDenied(_))));
    std::fs::remove_dir_all(root).unwrap();
}

// --------------------------------------------------------------------------------------------------- watches

#[test]
fn watches_match_sum_and_count_restarts() {
    let root = tree("server.t0");
    let watches = json!({"watches": [
        {"name": "db", "match": {"systemd_unit": "postgresql", "user": "postgres"}, "alert_if_absent": true},
        {"name": "db-file", "match": {"pidfile": "/run/postgresql/17-main.pid"}},
        {"name": "api", "match": {"container": "api"}, "aggregate": "each"},
        {"name": "exe", "match": {"exe": "/usr/{lib,local}/**", "cmdline": "/.* (-D|server).*/"}},
        {"name": "gone", "match": {"name": "nothing*"}, "alert_if_absent": true},
        {"name": "half", "match": {"name": "node", "user": "postgres"}}
    ]});
    let mut run = Run::new("process_watch", watches, Arc::new(linux(&root)));
    let (s, r) = run.result();
    assert!(matches!(r, Err(CollectError::Unavailable(m)) if m.contains("containers collector")));
    assert_eq!(count(&s, "krm.watch.up", &[("watch", "api")]), 0);
    *run.stats.containers.lock().unwrap() = Some(HashMap::from([("a1".repeat(32), "api".to_string())]));

    apply_tree(&root, "server.t1");
    let s = run.samples();
    let up = |s: &[Sample], w: &str| value(s, "krm.watch.up", &[("watch", w)]);
    assert_eq!(["db", "db-file", "api", "exe", "gone", "half"].map(|w| up(&s, w)), [1.0, 1.0, 1.0, 1.0, 0.0, 0.0]);
    assert_eq!(count(&s, "krm.watch.up", &[("alert_if_absent", "true")]), 2);
    let exe = ("watch", "exe");
    assert_eq!(value(&s, "krm.watch.processes", &[exe]), 2.0);
    assert!(close(value(&s, "krm.watch.cpu.utilization", &[exe]), 0.3));
    assert_eq!(value(&s, "krm.watch.memory.usage", &[exe]), 130_000.0 * 4096.0);
    assert_eq!(value(&s, "krm.watch.open_file_descriptor.count", &[exe]), 12.0);
    assert_eq!(value(&s, "krm.watch.disk.io", &[exe, ("direction", "read")]), 2_400.0);
    assert_eq!(value(&s, "krm.watch.uptime", &[exe]), 9_910.0);
    assert_eq!(count(&s, "krm.watch.memory.usage", &[("watch", "gone")]), 0);
    let api = [("watch", "api"), ("process.pid", "900"), ("process.name", "node")];
    assert!(close(value(&s, "krm.watch.cpu.utilization", &api), 0.25));

    // postgres comes back with another pid: one restart, and its IO goes on counting
    apply_tree(&root, "server.t2");
    let s = run.samples();
    for w in ["db", "db-file"] {
        assert_eq!((up(&s, w), value(&s, "krm.watch.restarts", &[("watch", w)])), (1.0, 1.0), "{w}");
    }
    assert_eq!(value(&s, "krm.watch.disk.io", &[("watch", "db"), ("direction", "read")]), 1_800.0);
    std::fs::remove_dir_all(root).unwrap();
}

// ------------------------------------------------------------------------------------------------- containers

/// A Docker Engine API that answers `path → body`; an array under a stats path is answered one element per call, and
/// an unknown path is a 404. `"silent"` accepts the request and never answers, `"endless"` never stops answering.
fn engine(mut routes: serde_json::Map<String, Value>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let calls: Mutex<HashMap<String, usize>> = Mutex::default();
    routes.retain(|_, v| !v.is_null());
    let state = Arc::new((routes, calls));
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let state = state.clone();
            std::thread::spawn(move || {
                let mut reader = BufReader::new(conn);
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let path = line.split(' ').nth(1).unwrap_or("").to_string();
                while reader.read_line(&mut line).is_ok_and(|n| n > 2) {}
                match state.0.get(&path).and_then(Value::as_str) {
                    Some("silent") => return std::thread::park(),
                    Some("endless") => {
                        let mut conn = reader.into_inner();
                        let _ = conn.write_all(b"HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n");
                        while conn.write_all(&[b' '; 65536]).is_ok() {}
                        return;
                    }
                    _ => {}
                }
                let body = state.0.get(&path).map(|v| match v {
                    Value::Array(all) if path.contains("/stats") => {
                        let mut calls = state.1.lock().unwrap();
                        let n = calls.entry(path.clone()).or_default();
                        *n += 1;
                        all[(*n - 1).min(all.len() - 1)].to_string()
                    }
                    v => v.to_string(),
                });
                let (status, body) = body.map_or(("404 Not Found", "{}".to_string()), |b| ("200 OK", b));
                let mut conn = reader.into_inner();
                let _ = write!(
                    conn,
                    "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: \
                     close\r\n\r\n{body}",
                    body.len()
                );
            });
        }
    });
    url
}

fn recorded_engine(name: &str) -> String {
    let src = std::fs::read_to_string(fixture(&format!("containers/{name}.json"))).unwrap();
    engine(serde_json::from_str(&src).unwrap())
}

fn no_host() -> Arc<dyn Host> {
    Arc::new(RecordedHost::new(vec![Snapshot::default()]))
}

#[test]
fn docker_and_podman_containers() {
    let sockets = [recorded_engine("docker"), recorded_engine("podman")];
    let mut run = Run::new("containers", json!({"sockets": sockets, "labels": ["com.docker.compose.*"]}), no_host());
    let s = run.samples();
    assert_eq!(count(&s, "container.cpu.usage", &[]), 0, "CPU use needs two readings");
    let s = run.samples();
    // a removed container (404) and pause containers are left out
    assert_eq!(label_values(&s, "krm.container.state", "container.name"), ["api", "db", "job", "worker"]);
    let api = [
        ("container.name", "api"),
        ("container.id", "a1a1a1a1a1a1"),
        ("container.image.name", "ghcr.io/acme/api:3"),
        ("container.runtime", "docker"),
        ("container.label.com.docker.compose.project", "shop"),
    ];
    assert_eq!(value(&s, "container.cpu.time", &api), 20.0);
    assert!(close(value(&s, "container.cpu.usage", &api), 1.5));
    assert!(close(value(&s, "container.cpu.utilization", &api), 0.75), "of its limit of 2 CPUs");
    assert_eq!(value(&s, "container.memory.usage", &api), 1.5e8, "without the inactive page cache");
    assert_eq!(value(&s, "container.memory.cache", &api), 6e7);
    assert_eq!(value(&s, "container.memory.limit", &api), 536_870_912.0);
    assert_eq!(value(&s, "container.disk.io", &[api[0], ("direction", "read")]), 4_100.0);
    assert_eq!(value(&s, "container.network.io", &[api[0], ("direction", "transmit")]), 2_002.0);
    assert_eq!(value(&s, "container.uptime", &api), 10_810.0);
    assert_eq!(value(&s, "container.restarts", &api), 2.0);
    assert_eq!(value(&s, "container.healthy", &api), 1.0);

    let db = ("container.name", "db");
    assert_eq!(value(&s, "container.healthy", &[db]), 0.0);
    assert!(close(value(&s, "container.cpu.utilization", &[db]), 0.025), "of the machine's 4 CPUs");
    assert_eq!((value(&s, "container.memory.usage", &[db]), value(&s, "container.memory.cache", &[db])), (60.0, 50.0));
    assert_eq!(count(&s, "container.memory.limit", &[db]), 0);
    assert_eq!(count(&s, "container.network.io", &[db]), 0, "host network");
    assert_eq!(value(&s, "container.uptime", &[db]), 10_810.0, "a start time with an offset");

    let job = ("container.name", "job");
    assert_eq!(value(&s, "krm.container.state", &[job, ("state", "exited")]), 1.0);
    assert_eq!(value(&s, "container.restarts", &[job]), 5.0);
    assert_eq!(count(&s, "container.cpu.time", &[job]), 0);
    let worker = [("container.name", "worker"), ("container.runtime", "podman"), ("state", "paused")];
    assert_eq!(value(&s, "krm.container.state", &worker), 1.0);

    let names = run.stats.containers.lock().unwrap().clone().unwrap();
    assert_eq!(names[&"a1".repeat(32)], "api");
}

#[test]
fn container_filters() {
    let docker = recorded_engine("docker");
    let names = |filters: Value| {
        let mut run = Run::new("containers", json!({"sockets": [docker], "filters": filters}), no_host());
        label_values(&run.samples(), "krm.container.state", "container.name")
    };
    assert_eq!(names(json!({"labels": {"include": ["com.docker.compose.project=shop"]}})), ["api", "db"]);
    assert_eq!(names(json!({"images": {"exclude": ["ghcr.io/*", "busybox"]}})), ["db"]);
    assert_eq!(names(json!({"containers": {"include": ["/a.*|job/"]}})), ["api", "job"]);
}

#[test]
fn an_engine_that_does_not_answer() {
    // bound, then closed: nothing listens there
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let mut run = Run::new("containers", json!({"sockets": [format!("http://127.0.0.1:{port}")]}), no_host());
    let (s, r) = run.result();
    assert!(s.is_empty());
    assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.contains("start the container engine")), "{r:?}");
}

#[test]
fn a_bad_socket_leaves_the_other_engines() {
    let one = |answers: Value| engine(answers.as_object().unwrap().clone());
    let silent = one(json!({"/version": "silent"}));
    let endless = one(json!({"/version": {}, "/containers/json?all=true": "endless"}));
    let id = "ee".repeat(32);
    let stats = format!("/containers/{id}/stats?stream=false&one-shot=true");
    // answers the list, then nothing more
    let stuck = one(json!({"/version": {}, "/containers/json?all=true":
        [{"Id": id, "Names": ["/stuck"], "Image": "x", "State": "running"}],
        format!("/containers/{id}/json"): {}, stats: "silent"}));
    let sockets = json!([silent, endless, stuck, recorded_engine("docker")]);
    let mut run = Run::new("containers", json!({"sockets": sockets, "deadline": "5s"}), no_host());
    let started = std::time::Instant::now();
    let (s, r) = run.result();
    assert!(started.elapsed() < std::time::Duration::from_secs(5), "inside the deadline: {:?}", started.elapsed());
    assert_eq!(label_values(&s, "container.cpu.time", "container.name"), ["api", "db"]);
    assert_eq!(value(&s, "krm.container.state", &[("container.name", "stuck")]), 1.0);
    let Err(CollectError::Failed(why)) = r else { panic!("{r:?}") };
    for part in [format!("{silent} does not answer"), format!("{endless}: GET /containers/json answered more"), stuck] {
        assert!(why.contains(&part), "{part} in {why}");
    }
}

#[test]
fn five_hundred_containers_stay_inside_the_caps() {
    let mut routes = serde_json::Map::new();
    let mut list = Vec::new();
    for i in 0..620 {
        let id = format!("{i:064x}");
        // the 40 stopped ones come first in the list and last in the cap
        let state = if i < 40 { "exited" } else { "running" };
        list.push(json!({"Id": id, "Names": [format!("/c{i:03}")], "Image": "app:1", "State": state, "Labels": {}}));
        routes.insert(
            format!("/containers/{id}/json"),
            json!({"RestartCount": 1, "State": {"StartedAt": "2026-12-22T07:00:00Z"}, "HostConfig": {"Memory": 1024}}),
        );
        let stats = |s: u64, ns: u64| {
            json!({"read": format!("2026-12-22T10:00:{s:02}Z"), "networks": {"eth0": {"rx_bytes": 1, "tx_bytes": 1}},
                "cpu_stats": {"online_cpus": 8, "cpu_usage": {"total_usage": ns}},
                "memory_stats": {"usage": 9, "stats": {"inactive_file": 1, "file": 1}},
                "blkio_stats": {"io_service_bytes_recursive": [{"op": "read", "value": 1}, {"op": "write", "value": 1}]}})
        };
        routes.insert(
            format!("/containers/{id}/stats?stream=false&one-shot=true"),
            json!([stats(0, 1_000), stats(10, 2_000)]),
        );
    }
    routes.insert("/version".into(), json!({"Components": [{"Name": "Engine"}]}));
    routes.insert("/containers/json?all=true".into(), json!(list));
    let options = json!({"sockets": [engine(routes)], "deadline": "10s"});

    let mut run = Run::new("containers", options.clone(), no_host());
    let _ = run.result();
    let (s, r) = run.result();
    assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.starts_with("120 containers over the limit of 500")));
    let names = label_values(&s, "krm.container.state", "container.name");
    assert_eq!((names.len(), names[0].as_str(), names[499].as_str()), (500, "c040", "c539"));

    let active = |max_series: u32| {
        let cfg: ServerConfig =
            serde_json::from_value(json!({"max_series": max_series, "collectors": {"containers": options.clone()}}))
                .unwrap();
        let resolved = cfg.resolve();
        let stats = Arc::new(Stats::default());
        let mut p = Pipeline::new("m", "h", &cfg, &resolved, stats.clone());
        p.process(&run.due, 0, s.clone(), &mut Vec::new());
        let load = |a: &std::sync::atomic::AtomicU64| a.load(std::sync::atomic::Ordering::Relaxed);
        (load(&stats.series_active), load(&stats.series_dropped))
    };
    let all = s.len() as u64;
    assert_eq!(active(ServerConfig::default().max_series), (all, 0), "500 containers fit the default cap");
    assert_eq!(active(1_000), (1_000, all - 1_000));
}

#[test]
fn containerd_tasks_from_cgroup_v2() {
    let root = tree("k3s.t0");
    // an engine without containers, so the test never asks the real one of this machine
    let empty = engine(serde_json::Map::from_iter([
        ("/version".to_string(), json!({"Components": []})),
        ("/containers/json?all=true".to_string(), json!([])),
    ]));
    let mut run = Run::new("containers", json!({"sockets": [empty]}), Arc::new(linux(&root)));
    run.samples();
    apply_tree(&root, "k3s.t1");
    let s = run.samples();
    // no pause container, and Docker's own namespace is the engine's
    assert_eq!(label_values(&s, "krm.container.state", "container.name"), ["agent", "app", "cache"]);
    let app = [
        ("container.name", "app"),
        ("container.runtime", "containerd"),
        ("container.image.name", "docker.io/library/app:1.2"),
        ("k8s.pod.name", "web-7d9f"),
        ("k8s.namespace.name", "shop"),
    ];
    assert!(close(value(&s, "container.cpu.usage", &app), 0.25));
    assert!(close(value(&s, "container.cpu.utilization", &app), 0.5));
    assert_eq!(value(&s, "container.memory.usage", &app), 2.1e8);
    assert_eq!(value(&s, "container.memory.limit", &app), 536_870_912.0);
    assert_eq!(value(&s, "container.disk.io", &[app[0], ("direction", "write")]), 9_193.0);
    assert_eq!(value(&s, "container.network.io", &[app[0], ("direction", "receive")]), 1_000.0);
    assert_eq!(value(&s, "container.uptime", &app), 1_010.0);
    assert_eq!(value(&s, "container.restarts", &app), 0.0);
    let agent = ("container.name", "agent");
    assert_eq!(value(&s, "container.restarts", &[agent]), 1.0, "a new id under the same name");
    assert_eq!(count(&s, "container.network.io", &[agent]), 0, "host network");
    assert_eq!(value(&s, "krm.container.state", &[("container.name", "cache"), ("state", "paused")]), 1.0);

    std::fs::remove_file(root.join("sys/fs/cgroup/cgroup.controllers")).unwrap();
    let (_, r) = run.result();
    assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.contains("cgroup v2")), "{r:?}");
    std::fs::remove_dir_all(root).unwrap();
}

// ------------------------------------------------------------------------------------------ GPUs and batteries

#[test]
fn nvidia_gpus_from_recorded_nvml_readings() {
    let src = std::fs::read_to_string(fixture("gpu/nvidia.json")).unwrap();
    let host: Arc<dyn Host> = Arc::new(RecordedHost::from_json(&src).unwrap());
    let s = Run::new("gpu", json!({}), host.clone()).samples();
    let a = [("gpu", "0"), ("hw.name", "NVIDIA H100 80GB HBM3")];
    assert_eq!(value(&s, "hw.gpu.utilization", &a), 0.93);
    assert_eq!(value(&s, "hw.gpu.memory.utilization", &a), 0.8);
    assert_eq!(value(&s, "hw.gpu.power", &a), 612.5);
    assert_eq!(value(&s, "hw.gpu.clock", &[a[0], ("clock", "core")]), 1.98e9);
    assert_eq!(count(&s, "hw.gpu.fan.speed", &a), 0, "a passively cooled card");
    let vllm = [a[0], ("process.pid", "4200"), ("process.name", "vllm")];
    assert_eq!(value(&s, "krm.gpu.process.memory.usage", &vllm), 17_179_869_184.0);
    assert_eq!(value(&s, "hw.gpu.fan.speed", &[("gpu", "1")]), 0.3);
    let (s, r) = Run::new("gpu", json!({"max_items": 1, "max_processes": 1}), host.clone()).result();
    assert_eq!((count(&s, "hw.gpu.power", &[]), count(&s, "krm.gpu.process.memory.usage", &[])), (1, 1));
    assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.contains("collectors.gpu.max_items")), "{r:?}");
    let s = Run::new("gpu", json!({"filters": {"models": {"include": ["*H100*"]}}}), host).samples();
    assert_eq!(label_values(&s, "hw.gpu.utilization", "gpu"), ["0"]);
}

#[test]
fn amd_gpus_and_batteries_from_sysfs() {
    let root = tree("laptop");
    let host: Arc<dyn Host> = Arc::new(linux(&root));
    let s = Run::new("gpu", json!({}), host.clone()).samples();
    assert_eq!(label_values(&s, "hw.gpu.utilization", "hw.name"), ["AMD 0x15bf", "Radeon RX 7900 XTX"]);
    let g = ("gpu", "card1");
    assert_eq!(value(&s, "hw.gpu.utilization", &[g]), 0.37);
    assert_eq!(value(&s, "hw.gpu.memory.utilization", &[g]), 0.25);
    assert_eq!(value(&s, "hw.gpu.temperature", &[g]), 56.0);
    assert_eq!((value(&s, "hw.gpu.power", &[g]), value(&s, "hw.gpu.power.limit", &[g])), (120.0, 355.0));
    assert_eq!(value(&s, "hw.gpu.fan.speed", &[g]), 0.2);
    assert_eq!(value(&s, "hw.gpu.clock", &[g, ("clock", "memory")]), 1.249e9);

    let mut run = Run::new("battery", json!({}), host.clone());
    let s = run.samples();
    assert_eq!(label_values(&s, "hw.battery.charge", "battery"), ["BAT0"], "not the mouse");
    assert_eq!(value(&s, "hw.battery.charge", &[]), 0.64);
    assert_eq!(value(&s, "hw.battery.time_left", &[("state", "discharging")]), 14_400.0);
    assert!(close(value(&s, "krm.battery.health", &[]), 50.0 / 57.0));
    assert_eq!(value(&s, "krm.battery.cycles", &[]), 311.0);
    std::fs::write(root.join("sys/class/power_supply/BAT0/status"), "Charging\n").unwrap();
    let s = run.samples();
    assert_eq!(value(&s, "krm.battery.state", &[("state", "charging")]), 1.0);
    assert_eq!(value(&s, "krm.battery.state", &[("state", "discharging")]), 0.0, "the state it left");
    assert_eq!(count(&run.samples(), "krm.battery.state", &[]), 1);

    // the driver is there and this build cannot load NVML: say which build can
    std::fs::create_dir_all(root.join("proc/driver/nvidia")).unwrap();
    std::fs::write(root.join("proc/driver/nvidia/version"), "NVRM version: 590.44\n").unwrap();
    let (s, r) = Run::new("gpu", json!({}), host).result();
    assert_eq!(count(&s, "hw.gpu.utilization", &[]), 2, "AMD cards still report");
    if !cfg!(all(target_os = "linux", target_env = "gnu")) {
        assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.contains("-gpu")), "{r:?}");
    }
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn a_machine_without_gpu_or_battery_says_so() {
    let root = tree("server.t0");
    let host: Arc<dyn Host> = Arc::new(linux(&root));
    for name in ["gpu", "battery"] {
        let (s, r) = Run::new(name, json!({}), host.clone()).result();
        assert!(s.is_empty() && matches!(r, Err(CollectError::Unavailable(_))), "{name}");
    }
    std::fs::remove_dir_all(root).unwrap();
}

// ------------------------------------------------------------------------------------------ services and TCP

#[test]
fn systemd_units() {
    let show = "Id=nginx.service\nNRestarts=2\nLoadState=loaded\nActiveState=active\nSubState=running\n\n\
        Id=backup.service\nNRestarts=0\nLoadState=loaded\nActiveState=failed\nSubState=failed\n\n\
        Id=ntp.service\nLoadState=not-found\nActiveState=inactive\nSubState=dead\n\n\
        Id=apt.timer\nLoadState=loaded\nActiveState=active\nSubState=waiting\n";
    let healed = show.replace("ActiveState=failed\nSubState=failed", "ActiveState=active\nSubState=running");
    let snap = |out: &str| Snapshot {
        commands: Some(BTreeMap::from([("systemctl show".to_string(), out.to_string())])),
        ..Snapshot::default()
    };
    let host = Arc::new(RecordedHost::new(vec![snap(show), snap(&healed)]));
    let mut run = Run::new("systemd", json!({}), host.clone());
    let s = run.samples();
    assert_eq!(label_values(&s, "krm.systemd.unit.state", "unit"), ["backup.service", "nginx.service"]);
    let failed = [("unit", "backup.service"), ("state", "failed"), ("sub_state", "failed")];
    assert_eq!(value(&s, "krm.systemd.unit.state", &failed), 1.0);
    assert_eq!(value(&s, "krm.systemd.units.failed", &[]), 1.0);
    assert_eq!(value(&s, "krm.systemd.unit.restarts", &[("unit", "nginx.service")]), 2.0);
    host.advance();
    let s = run.samples();
    assert_eq!((value(&s, "krm.systemd.unit.state", &failed), value(&s, "krm.systemd.units.failed", &[])), (0.0, 0.0));

    let (s, r) = Run::new("systemd", json!({"max_items": 1}), host.clone()).result();
    assert_eq!(count(&s, "krm.systemd.unit.state", &[]), 1);
    assert!(matches!(&r, Err(CollectError::Unavailable(m)) if m.contains("1 units over the limit of 1")), "{r:?}");

    let all = json!({"filters": {"units": {"include": ["*.timer"]}}});
    let s = Run::new("systemd", all, host).samples();
    assert_eq!(label_values(&s, "krm.systemd.unit.state", "unit"), ["apt.timer"]);
    // KRM in a container cannot ask the host's systemd
    let err = LinuxHost::system(Path::new("/host")).command(&["systemctl", "show"], TOOL_TIMEOUT).unwrap_err();
    assert!(err.to_string().contains("krm service install"), "{err}");
}

#[test]
fn windows_services() {
    let svc = |name: &str, state: &str, auto_start| WinService { name: name.into(), state: state.into(), auto_start };
    let snap = Snapshot {
        windows_services: Some(vec![
            svc("W32Time", "stopped", false),
            svc("MSSQLSERVER", "stopped", true),
            svc("Dnscache", "running", true),
        ]),
        ..Snapshot::default()
    };
    let s = Run::new("windows_services", json!({}), Arc::new(RecordedHost::new(vec![snap]))).samples();
    assert_eq!(value(&s, "krm.windows.service.up", &[("service", "MSSQLSERVER")]), 0.0);
    assert_eq!(value(&s, "krm.windows.service.up", &[("service", "Dnscache")]), 1.0);
    assert_eq!(count(&s, "krm.windows.service.up", &[]), 2, "only services that start with Windows");
    assert_eq!(value(&s, "krm.windows.service.state", &[("service", "W32Time"), ("state", "stopped")]), 1.0);
}

#[test]
fn tcp_states_and_ports() {
    let root = tree("server.t0");
    let s = Run::new("tcp", json!({"ports": [5432, 443]}), Arc::new(linux(&root))).samples();
    let by = |state| value(&s, "system.network.connection.count", &[("state", state)]);
    assert_eq!([by("established"), by("listen"), by("time_wait"), by("closing")], [3.0, 2.0, 1.0, 0.0]);
    let port = |p, state| value(&s, "krm.tcp.port.connections", &[("port", p), ("state", state)]);
    assert_eq!([port("5432", "established"), port("443", "listen"), port("443", "time_wait")], [2.0, 1.0, 1.0]);
    assert_eq!(value(&s, "krm.tcp.retransmits", &[]), 4_242.0);
    assert_eq!(value(&s, "krm.tcp.listen.drops", &[]), 5.0);
    std::fs::remove_dir_all(root).unwrap();
}
