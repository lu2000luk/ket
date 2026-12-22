//! The Docker Engine API over its socket, for Docker and Podman (whose compatible API answers the same calls): list,
//! inspect and one-shot stats (26 §4.3). Read-only, and only the fields KRM uses, so any engine version works.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use reqwest::{Client, StatusCode};
use serde_json::Value;
use tokio::sync::Semaphore;

use super::CollectError;
use super::containers::{Container, Usage};
use super::host::R;

/// API calls in flight per engine.
const CONCURRENCY: usize = 16;
/// Largest answers KRM reads: a rootless socket belongs to its user, who can answer anything. The list takes about 4 KiB
/// per container.
const MAX_LIST: usize = 16 << 20;
const MAX_ANSWER: usize = 1 << 20;
const PICK_SOCKETS: &str = "name the sockets to read in collectors.containers.sockets";

/// Where an engine listens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Endpoint {
    Unix(PathBuf),
    /// The name after `\\.\pipe\`.
    Pipe(String),
    Http(String),
}

impl Endpoint {
    pub fn parse(s: &str) -> Result<Self, String> {
        let err = || format!("{s:?} must be unix:///path, npipe://name or http://host:port");
        let (scheme, rest) = s.split_once("://").ok_or_else(err)?;
        match scheme {
            "unix" if rest.starts_with('/') => Ok(Self::Unix(rest.into())),
            // docker writes npipe:////./pipe/docker_engine
            "npipe" => Some(rest.trim_start_matches("//./pipe/"))
                .filter(|n| !n.is_empty() && !n.contains('/'))
                .map(|n| Self::Pipe(n.into()))
                .ok_or_else(err),
            "http" | "https" if !rest.is_empty() => Ok(Self::Http(s.trim_end_matches('/').into())),
            _ => Err(err()),
        }
    }
}

impl std::fmt::Display for Endpoint {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unix(p) => write!(f, "unix://{}", p.display()),
            Self::Pipe(n) => write!(f, "npipe://{n}"),
            Self::Http(u) => f.write_str(u),
        }
    }
}

/// The sockets engines use by default, under `root` (`host_root`) and as mounted into KRM's own container.
pub fn default_endpoints(root: Option<&Path>) -> Vec<Endpoint> {
    if cfg!(windows) {
        return ["docker_engine", "podman-machine-default"].map(|n| Endpoint::Pipe(n.into())).into();
    }
    let mut roots = vec![Path::new("/")];
    roots.extend(root.filter(|r| *r != Path::new("/")));
    let mut out = Vec::new();
    for root in roots {
        let mut add = |p: PathBuf| {
            if p.exists() {
                // /var/run is a link to /run
                let real = p.canonicalize().unwrap_or(p);
                if !out.contains(&Endpoint::Unix(real.clone())) {
                    out.push(Endpoint::Unix(real));
                }
            }
        };
        for p in ["var/run/docker.sock", "run/docker.sock", "run/podman/podman.sock"] {
            add(root.join(p));
        }
        for user in super::linux::sorted_dir(&root.join("run/user")) {
            add(user.join("docker.sock"));
            add(user.join("podman/podman.sock"));
        }
        if cfg!(target_os = "macos") {
            for home in super::linux::sorted_dir(&root.join("Users")) {
                add(home.join(".docker/run/docker.sock"));
            }
        }
    }
    out
}

/// Why an engine could not be asked, in words that say what to do.
pub fn connect_error(ep: &Endpoint, kind: ErrorKind, detail: &str) -> CollectError {
    match (kind, ep) {
        (ErrorKind::NotFound, _) => CollectError::Unavailable(format!("no container engine at {ep}")),
        (ErrorKind::ConnectionRefused, _) => {
            CollectError::Unavailable(format!("nothing answers at {ep}: start the container engine"))
        }
        (ErrorKind::PermissionDenied, Endpoint::Pipe(_)) => CollectError::PermissionDenied(format!(
            "may not open {ep}: add KRM's service account to the docker-users group, or reinstall with \
             `krm service install --run-as LocalSystem`"
        )),
        (ErrorKind::PermissionDenied, _) if ep.to_string().contains("podman") => {
            CollectError::PermissionDenied(format!(
                "may not open {ep}: reinstall with `krm service install --run-as root` (Podman's socket is its \
                     owner's only)"
            ))
        }
        (ErrorKind::PermissionDenied, _) => CollectError::PermissionDenied(format!(
            "may not open {ep}: add the krm user to the socket's group (`sudo usermod -aG docker krm && sudo \
             systemctl restart krm`), or reinstall with `krm service install --group docker`"
        )),
        _ => CollectError::Failed(format!("{ep}: {detail}")),
    }
}

/// A socket that accepts and never answers (a stuck engine, or no engine at all).
fn silent(ep: &Endpoint) -> CollectError {
    CollectError::Failed(format!("{ep} does not answer in time: restart that container engine, or {PICK_SOCKETS}"))
}

/// Opens and closes the socket, for an error reqwest would only report as "error sending request". Async, because a
/// blocking `connect` waits forever on a socket with a full backlog.
async fn probe(ep: &Endpoint) -> R<()> {
    let r: std::io::Result<()> = match ep {
        #[cfg(unix)]
        Endpoint::Unix(p) => tokio::net::UnixStream::connect(p).await.map(|_| ()),
        #[cfg(not(unix))]
        Endpoint::Unix(_) => Err(ErrorKind::NotFound.into()),
        #[cfg(windows)]
        Endpoint::Pipe(n) => match std::fs::OpenOptions::new().read(true).write(true).open(format!(r"\\.\pipe\{n}")) {
            Err(e) if e.raw_os_error() == Some(PIPE_BUSY) => Ok(()),
            r => r.map(|_| ()),
        },
        #[cfg(not(windows))]
        Endpoint::Pipe(_) => Err(ErrorKind::NotFound.into()),
        Endpoint::Http(_) => Ok(()),
    };
    r.map_err(|e| connect_error(ep, e.kind(), &e.to_string()))
}

/// The innermost error says what happened ("connection refused"), the outer ones do not.
fn innermost(e: &reqwest::Error) -> &(dyn std::error::Error + 'static) {
    let mut at: &(dyn std::error::Error + 'static) = e;
    while let Some(inner) = at.source() {
        at = inner;
    }
    at
}

/// `ERROR_PIPE_BUSY`: the pipe exists and every instance serves someone else right now.
const PIPE_BUSY: i32 = 231;

fn pipe_busy(e: &reqwest::Error) -> bool {
    cfg!(windows) && innermost(e).downcast_ref::<std::io::Error>().is_some_and(|e| e.raw_os_error() == Some(PIPE_BUSY))
}

/// One engine that answered.
#[derive(Clone)]
pub struct Engine {
    http: Client,
    base: String,
    ep: Endpoint,
    timeout: Duration,
    slots: Arc<Semaphore>,
    pub runtime: &'static str,
}

impl Engine {
    /// The engine at `ep` and its containers, within `timeout`; later calls each get the same time.
    pub async fn open(ep: &Endpoint, timeout: Duration) -> R<(Self, Vec<Container>)> {
        let listed = async {
            let engine = Self::connect(ep, timeout).await?;
            let all = engine.list().await?;
            Ok((engine, all))
        };
        tokio::time::timeout(timeout, listed).await.unwrap_or_else(|_| Err(silent(ep)))
    }

    async fn connect(ep: &Endpoint, timeout: Duration) -> R<Self> {
        probe(ep).await?;
        crate::transport::client::install_crypto();
        let mut b = Client::builder().timeout(timeout).no_proxy();
        match ep {
            #[cfg(unix)]
            Endpoint::Unix(p) => b = b.unix_socket(p.clone()),
            #[cfg(windows)]
            Endpoint::Pipe(n) => b = b.windows_named_pipe(format!(r"\\.\pipe\{n}")),
            _ => {}
        }
        let http = b.build().map_err(|e| CollectError::Failed(format!("{ep}: {e}")))?;
        let base = match ep {
            Endpoint::Http(u) => u.clone(),
            _ => "http://localhost".into(),
        };
        let mut engine = Self {
            http,
            base,
            ep: ep.clone(),
            timeout,
            slots: Arc::new(Semaphore::new(CONCURRENCY)),
            runtime: "docker",
        };
        let v = engine.get("/version", MAX_ANSWER).await?.unwrap_or_default();
        let podman = |c: &Value| c["Name"].as_str().is_some_and(|n| n.starts_with("Podman"));
        if v["Components"].as_array().is_some_and(|c| c.iter().any(podman)) {
            engine.runtime = "podman";
        }
        Ok(engine)
    }

    /// `None` when the container is gone (404) or not running (409).
    async fn get(&self, path: &str, max: usize) -> R<Option<Value>> {
        let _slot = self.slots.acquire().await;
        let fail = |e: &reqwest::Error| {
            if e.is_timeout() {
                return silent(&self.ep);
            }
            let at = innermost(e);
            let kind = at.downcast_ref::<std::io::Error>().map_or(ErrorKind::Other, |e| e.kind());
            connect_error(&self.ep, kind, &at.to_string())
        };
        let started = std::time::Instant::now();
        let mut res = loop {
            match self.http.get(format!("{}{path}", self.base)).send().await {
                // all instances of a Windows pipe are taken for a moment
                Err(e) if pipe_busy(&e) && started.elapsed() < self.timeout => {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                r => break r.map_err(|e| fail(&e))?,
            }
        };
        match res.status() {
            s if s.is_success() => {
                let mut body = Vec::new();
                while let Some(chunk) = res.chunk().await.map_err(|e| fail(&e))? {
                    if body.len() + chunk.len() > max {
                        return Err(CollectError::Failed(format!(
                            "{}: GET {} answered more than {} MiB: {PICK_SOCKETS}",
                            self.ep,
                            path.split('?').next().unwrap(),
                            max >> 20
                        )));
                    }
                    body.extend_from_slice(&chunk);
                }
                serde_json::from_slice(&body).map(Some).map_err(|e| {
                    CollectError::Failed(format!("{}: not a container engine's answer ({e}): {PICK_SOCKETS}", self.ep))
                })
            }
            StatusCode::NOT_FOUND | StatusCode::CONFLICT => Ok(None),
            s => {
                Err(CollectError::Failed(format!("{}: GET {} answered {s}", self.ep, path.split('?').next().unwrap())))
            }
        }
    }

    async fn list(&self) -> R<Vec<Container>> {
        let v = self.get("/containers/json?all=true", MAX_LIST).await?.unwrap_or_default();
        Ok(v.as_array().into_iter().flatten().filter_map(|c| listed(c, self.runtime)).collect())
    }

    pub fn endpoint(&self) -> String {
        self.ep.to_string()
    }

    pub async fn inspect(&self, id: &str) -> R<Option<Inspect>> {
        Ok(self.get(&format!("/containers/{id}/json"), MAX_ANSWER).await?.map(|v| Inspect::parse(&v)))
    }

    pub async fn stats(&self, id: &str) -> R<Option<Usage>> {
        // one-shot: do not wait a second for a second sample; KRM keeps the previous one itself
        Ok(self
            .get(&format!("/containers/{id}/stats?stream=false&one-shot=true"), MAX_ANSWER)
            .await?
            .map(|v| usage(&v)))
    }
}

fn text(v: &Value) -> Option<String> {
    v.as_str().filter(|s| !s.is_empty()).map(str::to_string)
}

/// One entry of `GET /containers/json`; a pod's pause container is skipped.
fn listed(c: &Value, runtime: &'static str) -> Option<Container> {
    let labels: std::collections::BTreeMap<String, String> = c["Labels"]
        .as_object()
        .into_iter()
        .flatten()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap_or("").to_string()))
        .collect();
    let k8s = labels.get("io.kubernetes.container.name").cloned();
    if k8s.as_deref() == Some("POD") || c["IsInfra"] == true {
        return None;
    }
    let id = text(&c["Id"])?;
    let name = c["Names"][0].as_str().map(|n| n.trim_start_matches('/').to_string());
    let status = c["Status"].as_str().unwrap_or("");
    Some(Container {
        name: k8s.or(name).unwrap_or_else(|| id.chars().take(12).collect()),
        image: text(&c["Image"]).unwrap_or_default(),
        runtime,
        pod: labels.get("io.kubernetes.pod.name").cloned(),
        namespace: labels.get("io.kubernetes.pod.namespace").cloned(),
        state: text(&c["State"]).unwrap_or_else(|| "unknown".into()).to_ascii_lowercase(),
        healthy: if status.contains("(healthy)") {
            Some(true)
        } else {
            status.contains("(unhealthy)").then_some(false)
        },
        labels,
        id,
        ..Container::default()
    })
}

/// What only `inspect` tells; it changes rarely, so it is kept between runs.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Inspect {
    pub restarts: Option<u64>,
    pub started_s: Option<f64>,
    pub cpu_limit: Option<f64>,
    pub mem_limit: Option<u64>,
}

impl Inspect {
    fn parse(v: &Value) -> Self {
        let h = &v["HostConfig"];
        let n = |v: &Value| v.as_f64().filter(|n| *n > 0.0);
        Self {
            restarts: v["RestartCount"].as_u64(),
            // 0001-01-01 before the first start
            started_s: v["State"]["StartedAt"].as_str().and_then(parse_time).filter(|t| *t > 0.0),
            cpu_limit: n(&h["NanoCpus"])
                .map(|c| c / 1e9)
                .or_else(|| Some(n(&h["CpuQuota"])? / n(&h["CpuPeriod"]).unwrap_or(100_000.0))),
            mem_limit: n(&h["Memory"]).map(|m| m as u64),
        }
    }
}

/// A one-shot `stats` answer: cgroup v1 and v2 hosts, Podman, and Windows containers.
fn usage(v: &Value) -> Usage {
    let u = |v: &Value| v.as_u64();
    let mem = &v["memory_stats"];
    let windows = v["num_procs"].as_u64().is_some_and(|n| n > 0);
    // what `docker stats` subtracts: page cache the kernel can drop
    let inactive = u(&mem["stats"]["total_inactive_file"]).or_else(|| u(&mem["stats"]["inactive_file"])).unwrap_or(0);
    let io = |op: &str, win: &Value| {
        u(win).or_else(|| {
            let all = v["blkio_stats"]["io_service_bytes_recursive"].as_array()?;
            Some(
                all.iter()
                    .filter(|e| e["op"].as_str().is_some_and(|o| o.eq_ignore_ascii_case(op)))
                    .filter_map(|e| u(&e["value"]))
                    .sum(),
            )
        })
    };
    let net = |key: &str| {
        let all = v["networks"].as_object().filter(|n| !n.is_empty())?;
        Some(all.values().filter_map(|n| u(&n[key])).sum())
    };
    let cpu = &v["cpu_stats"];
    Usage {
        at_s: v["read"].as_str().and_then(parse_time),
        cpu_s: u(&cpu["cpu_usage"]["total_usage"]).map(|n| n as f64 / if windows { 1e7 } else { 1e9 }),
        cpus: u(&cpu["online_cpus"]).or_else(|| u(&v["num_procs"])).filter(|n| *n > 0),
        mem: u(&mem["privateworkingset"]).or_else(|| u(&mem["usage"]).map(|n| n.saturating_sub(inactive))),
        mem_cache: u(&mem["stats"]["total_cache"])
            .or_else(|| u(&mem["stats"]["file"]))
            .or_else(|| u(&mem["stats"]["cache"])),
        read: io("read", &v["storage_stats"]["read_size_bytes"]),
        write: io("write", &v["storage_stats"]["write_size_bytes"]),
        rx: net("rx_bytes"),
        tx: net("tx_bytes"),
    }
}

/// RFC 3339 (`2026-12-22T10:00:00.123456789Z`, `…+02:00`) → Unix seconds.
pub(crate) fn parse_time(s: &str) -> Option<f64> {
    let (date, time) = s.split_once(['T', ' '])?;
    let mut d = date.splitn(3, '-').map(|p| p.parse::<i64>().ok());
    let (y, m, day) = (d.next()??, d.next()??, d.next()??);
    let zone_at = time.find(['Z', 'z', '+', '-']).unwrap_or(time.len());
    let mut t = time[..zone_at].splitn(3, ':');
    let h: f64 = t.next()?.parse().ok()?;
    let min: f64 = t.next()?.parse().ok()?;
    let sec: f64 = t.next()?.parse().ok()?;
    let zone = &time[zone_at..];
    let offset = match zone.as_bytes().first() {
        Some(sign @ (b'+' | b'-')) => {
            let (zh, zm) = zone[1..].split_once(':')?;
            let secs = zh.parse::<f64>().ok()? * 3600.0 + zm.parse::<f64>().ok()? * 60.0;
            if *sign == b'+' { secs } else { -secs }
        }
        _ => 0.0,
    };
    // days since 1970-01-01 (Howard Hinnant's days_from_civil)
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + day - 1;
    let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468;
    Some(days as f64 * 86_400.0 + h * 3600.0 + min * 60.0 + sec - offset)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn endpoints() {
        assert_eq!(Endpoint::parse("unix:///run/x.sock"), Ok(Endpoint::Unix("/run/x.sock".into())));
        assert_eq!(Endpoint::parse("npipe:////./pipe/docker_engine"), Ok(Endpoint::Pipe("docker_engine".into())));
        assert_eq!(Endpoint::parse("npipe://docker_engine"), Ok(Endpoint::Pipe("docker_engine".into())));
        assert_eq!(Endpoint::parse("http://127.0.0.1:2375/"), Ok(Endpoint::Http("http://127.0.0.1:2375".into())));
        for bad in ["/run/x.sock", "unix://x.sock", "tcp://h:1", "npipe://", "http://"] {
            assert!(Endpoint::parse(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn permission_errors_name_the_grant() {
        let e = |ep: &str, k| connect_error(&Endpoint::parse(ep).unwrap(), k, "x");
        let CollectError::PermissionDenied(m) = e("unix:///run/docker.sock", ErrorKind::PermissionDenied) else {
            panic!()
        };
        assert!(m.contains("usermod -aG docker krm") && m.contains("--group docker"), "{m}");
        let CollectError::PermissionDenied(m) = e("unix:///run/podman/podman.sock", ErrorKind::PermissionDenied) else {
            panic!()
        };
        assert!(m.contains("--run-as root"), "{m}");
        let CollectError::PermissionDenied(m) = e("npipe://docker_engine", ErrorKind::PermissionDenied) else {
            panic!()
        };
        assert!(m.contains("docker-users"), "{m}");
        assert!(matches!(e("unix:///x", ErrorKind::ConnectionRefused), CollectError::Unavailable(_)));
        assert!(matches!(e("unix:///x", ErrorKind::Other), CollectError::Failed(_)));
    }

    #[test]
    fn times() {
        assert_eq!(parse_time("1970-01-02T00:00:01Z"), Some(86_401.0));
        assert_eq!(parse_time("2026-12-22T10:00:00.5Z"), Some(1_797_933_600.5));
        assert_eq!(parse_time("2026-12-22T12:00:00.5+02:00"), Some(1_797_933_600.5));
        assert!(parse_time("0001-01-01T00:00:00Z").unwrap() < 0.0);
        assert_eq!(parse_time("yesterday"), None);
    }

    #[test]
    fn windows_container_stats() {
        let u = usage(&json!({"read": "2026-12-22T10:00:00Z", "num_procs": 4,
            "cpu_stats": {"cpu_usage": {"total_usage": 50_000_000}},
            "memory_stats": {"privateworkingset": 1024, "commitbytes": 4096},
            "storage_stats": {"read_size_bytes": 10, "write_size_bytes": 20}}));
        assert_eq!((u.cpu_s, u.cpus, u.mem, u.read, u.write), (Some(5.0), Some(4), Some(1024), Some(10), Some(20)));
        assert_eq!(u.rx, None);
    }
}
