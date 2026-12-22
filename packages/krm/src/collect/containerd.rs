//! containerd without its gRPC API (26 §4.3): the running tasks from its state directory
//! (`io.containerd.runtime.v2.task/<namespace>/<id>/{config.json,init.pid}`), usage from each task's cgroup v2 directory.
//! Kubernetes (CRI) and nerdctl name their containers in the OCI annotations of `config.json`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use serde_json::Value;

use super::containers::{Container, Usage};
use super::host::R;
use super::linux::{file_name, num, parse_cpu_max, parse_limit, parse_net_dev, sorted_dir};
use super::procfs::{lossy, parse_pid_stat};
use super::{CollectError, note};

/// containerd's state directory: its own, k3s's and MicroK8s's.
const STATE_DIRS: &[&str] = &["run/containerd", "run/k3s/containerd", "var/snap/microk8s/common/run/containerd"];
const TASKS: &str = "io.containerd.runtime.v2.task";
/// Docker's own containers, listed by its engine API.
const DOCKER_NAMESPACE: &str = "moby";

/// What reading a running container needs.
#[derive(Debug, Clone)]
pub struct Task {
    pid: u32,
    cgroup: PathBuf,
    own_network: bool,
}

/// Restarts, counted as a new id under the same name (containerd keeps no count).
#[derive(Debug, Default)]
pub struct Restarts(HashMap<String, (String, u64)>);

impl Restarts {
    fn count(&mut self, key: &str, id: &str) -> u64 {
        let e = self.0.entry(key.to_string()).or_insert_with(|| (id.to_string(), 0));
        if e.0 != id {
            *e = (id.to_string(), e.1 + 1);
        }
        e.1
    }
}

/// The container id in a `/proc/<pid>/cgroup` text or cgroup path: 64 hex digits (`docker-<id>.scope`,
/// `cri-containerd-<id>.scope`, `/docker/<id>`).
pub fn id_in(cgroup: &str) -> Option<&str> {
    cgroup.split(|c: char| !c.is_ascii_hexdigit()).find(|p| p.len() == 64)
}

/// `linux.cgroupsPath` of an OCI spec as a path under `/sys/fs/cgroup`: a cgroupfs path as it is, or the systemd form
/// `slice:prefix:name`, where every `-` in the slice's name opens a parent slice.
fn cgroups_path(p: &str) -> String {
    let mut parts = p.splitn(3, ':');
    let (Some(slice), Some(prefix), Some(name)) = (parts.next(), parts.next(), parts.next()) else {
        return p.trim_start_matches('/').to_string();
    };
    let slice = if slice.is_empty() { "system.slice" } else { slice };
    let mut path = String::new();
    let mut at = String::new();
    for part in slice.trim_end_matches(".slice").split('-') {
        if !at.is_empty() {
            at.push('-');
        }
        at.push_str(part);
        path.push_str(&at);
        path.push_str(".slice/");
    }
    let scope = if prefix.is_empty() { name.to_string() } else { format!("{prefix}-{name}") };
    path + &scope + ".scope"
}

fn denied(e: std::io::Error, path: &Path) -> CollectError {
    match e.kind() {
        ErrorKind::PermissionDenied => CollectError::PermissionDenied(format!(
            "containerd: may not read {}: reinstall with `krm service install --run-as root` or `krm service install \
             --cap CAP_DAC_READ_SEARCH`",
            path.display()
        )),
        _ => e.into(),
    }
}

/// Every Docker host also runs a containerd, whose containers the engine already lists. The ones of k3s and MicroK8s are
/// nobody else's.
fn listed_by_engine(state: &str, e: &CollectError, engine: bool) -> bool {
    engine && state == STATE_DIRS[0] && matches!(e, CollectError::PermissionDenied(_))
}

/// Every task of every namespace but Docker's, and why a state directory could not be read. `engine`: a container engine
/// answered.
pub fn list(root: &Path, restarts: &mut Restarts, engine: bool) -> (Vec<(Container, Task)>, Option<CollectError>) {
    let (mut out, mut why) = (Vec::new(), None);
    let mut keys = HashSet::new();
    for state in STATE_DIRS {
        if let Err(e) = tasks_in(root, state, restarts, &mut keys, &mut out)
            && !listed_by_engine(state, &e, engine)
        {
            note(&mut why, e);
        }
    }
    if why.is_none() {
        restarts.0.retain(|k, _| keys.contains(k));
    }
    if !out.is_empty() && !root.join("sys/fs/cgroup/cgroup.controllers").exists() {
        out.clear();
        note(
            &mut why,
            CollectError::Unavailable(
                "containerd containers need cgroup v2, and this machine uses cgroup v1: boot with \
                 systemd.unified_cgroup_hierarchy=1"
                    .into(),
            ),
        );
    }
    (out, why)
}

fn tasks_in(
    root: &Path,
    state: &str,
    restarts: &mut Restarts,
    keys: &mut HashSet<String>,
    out: &mut Vec<(Container, Task)>,
) -> R<()> {
    let tasks = root.join(state).join(TASKS);
    let namespaces = match fs::read_dir(&tasks) {
        Ok(_) => sorted_dir(&tasks),
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(denied(e, &tasks)),
    };
    for ns in namespaces.iter().filter(|n| file_name(n) != DOCKER_NAMESPACE) {
        fs::read_dir(ns).map_err(|e| denied(e, ns))?;
        for dir in sorted_dir(ns) {
            let spec = match fs::read_to_string(dir.join("config.json")) {
                Ok(s) => s,
                Err(e) if e.kind() == ErrorKind::PermissionDenied => return Err(denied(e, &dir)),
                Err(_) => continue, // ended since the listing
            };
            let Ok(spec) = serde_json::from_str::<Value>(&spec) else { continue };
            let Some(pid) = fs::read_to_string(dir.join("init.pid")).ok().and_then(|p| num::<u32>(&p)) else {
                continue;
            };
            out.extend(task(root, &file_name(ns), &file_name(&dir), pid, &spec, restarts, keys));
        }
    }
    Ok(())
}

fn task(
    root: &Path,
    ns: &str,
    id: &str,
    pid: u32,
    spec: &Value,
    restarts: &mut Restarts,
    keys: &mut HashSet<String>,
) -> Option<(Container, Task)> {
    let ann: BTreeMap<String, String> = spec["annotations"]
        .as_object()
        .into_iter()
        .flatten()
        .map(|(k, v)| (k.clone(), v.as_str().unwrap_or("").to_string()))
        .collect();
    let get = |k: &str| ann.get(k).filter(|v| !v.is_empty()).cloned();
    // the pause container of a pod
    if get("io.kubernetes.cri.container-type").as_deref() == Some("sandbox") {
        return None;
    }
    let cgroups = root.join("sys/fs/cgroup");
    // where the kernel says it is; a private cgroup namespace shows `/../…`, then the spec's path is the way
    let cgroup = fs::read_to_string(root.join(format!("proc/{pid}/cgroup")))
        .ok()
        .and_then(|c| c.lines().find_map(|l| l.strip_prefix("0::/").map(str::to_string)))
        .filter(|p| !p.contains(".."))
        .map(|p| cgroups.join(p))
        .filter(|p| p.join("cpu.stat").exists())
        .unwrap_or_else(|| cgroups.join(cgroups_path(spec["linux"]["cgroupsPath"].as_str().unwrap_or(""))));
    let (pod, namespace) = (get("io.kubernetes.cri.sandbox-name"), get("io.kubernetes.cri.sandbox-namespace"));
    let name = get("io.kubernetes.cri.container-name")
        .or_else(|| get("nerdctl/name"))
        .unwrap_or_else(|| id.chars().take(64).collect());
    let key = format!("{ns}/{}/{}/{name}", namespace.as_deref().unwrap_or(""), pod.as_deref().unwrap_or(""));
    let read = |f: &str| fs::read_to_string(cgroup.join(f)).ok();
    let paused = read("cgroup.freeze").is_some_and(|f| f.trim() == "1");
    let stat = lossy(&root.join(format!("proc/{pid}/stat"))).ok();
    let restarts = restarts.count(&key, id);
    keys.insert(key);
    let c = Container {
        id: id.to_string(),
        name,
        image: get("io.kubernetes.cri.image-name").unwrap_or_default(),
        runtime: "containerd",
        pod,
        namespace,
        labels: ann.clone(),
        state: match (stat.is_some(), paused) {
            (false, _) => "exited",
            (true, true) => "paused",
            (true, false) => "running",
        }
        .into(),
        healthy: None,
        restarts: Some(restarts),
        uptime_s: stat.and_then(|s| parse_pid_stat(&s, uptime(root)?, 1)).map(|p| p.uptime_s),
        cpu_limit: read("cpu.max").and_then(|s| parse_cpu_max(&s)),
        mem_limit: read("memory.max").and_then(|s| parse_limit(&s)),
    };
    let own_network =
        spec["linux"]["namespaces"].as_array().is_some_and(|n| n.iter().any(|n| n["type"].as_str() == Some("network")));
    Some((c, Task { pid, cgroup, own_network }))
}

fn uptime(root: &Path) -> Option<f64> {
    num(fs::read_to_string(root.join("proc/uptime")).ok()?.split_whitespace().next()?)
}

/// A `key value` line of `cpu.stat` or `memory.stat`.
fn field(src: &str, key: &str) -> Option<u64> {
    src.lines().find_map(|l| num(l.strip_prefix(key)?.strip_prefix(' ')?))
}

/// The task's counters; empty when it ended since the listing.
pub fn usage(root: &Path, t: &Task) -> R<Usage> {
    let read = |f: &str| match fs::read_to_string(t.cgroup.join(f)) {
        Err(e) if e.kind() == ErrorKind::PermissionDenied => Err(denied(e, &t.cgroup)),
        r => Ok(r.ok()),
    };
    let mem_stat = read("memory.stat")?.unwrap_or_default();
    let io_stat = read("io.stat")?;
    let io = |key: &str| {
        let words = io_stat.as_deref()?.split_whitespace();
        Some(words.filter_map(|w| num::<u64>(w.strip_prefix(key)?)).sum())
    };
    // /proc/<pid>/net is the container's network namespace
    let net = fs::read_to_string(root.join(format!("proc/{}/net/dev", t.pid)))
        .ok()
        .filter(|_| t.own_network)
        .map(|s| parse_net_dev(&s).into_iter().filter(|n| n.interface != "lo").collect::<Vec<_>>());
    let cpus = fs::read_to_string(root.join("proc/stat")).ok().map(|s| super::linux::parse_stat(&s).1.len() as u64);
    Ok(Usage {
        at_s: uptime(root),
        cpu_s: read("cpu.stat")?.and_then(|s| field(&s, "usage_usec")).map(|us| us as f64 / 1e6),
        cpus,
        mem: read("memory.current")?
            .and_then(|s| num::<u64>(&s))
            .map(|n| n.saturating_sub(field(&mem_stat, "inactive_file").unwrap_or(0))),
        mem_cache: field(&mem_stat, "file"),
        read: io("rbytes="),
        write: io("wbytes="),
        rx: net.as_ref().map(|n| n.iter().map(|i| i.rx_bytes).sum()),
        tx: net.as_ref().map(|n| n.iter().map(|i| i.tx_bytes).sum()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_state_directory_of_root_names_the_grant() {
        let e = denied(ErrorKind::PermissionDenied.into(), Path::new("/run/k3s/containerd"));
        assert!(
            matches!(&e, CollectError::PermissionDenied(m) if m.contains("/run/k3s") && m.contains("--run-as root")),
            "{e}"
        );
        // on a Docker host only containerd's own directory is Docker's
        assert!(listed_by_engine("run/containerd", &e, true));
        assert!(!listed_by_engine("run/containerd", &e, false) && !listed_by_engine("run/k3s/containerd", &e, true));
    }

    #[test]
    fn cgroup_paths() {
        assert_eq!(
            cgroups_path("kubepods-besteffort-pod1a.slice:cri-containerd:abc"),
            "kubepods.slice/kubepods-besteffort.slice/kubepods-besteffort-pod1a.slice/cri-containerd-abc.scope"
        );
        assert_eq!(cgroups_path("system.slice:nerdctl:abc"), "system.slice/nerdctl-abc.scope");
        assert_eq!(cgroups_path("/default/abc"), "default/abc");
    }

    #[test]
    fn container_ids_in_cgroups() {
        let id = "a1".repeat(32);
        for p in [format!("0::/system.slice/docker-{id}.scope"), format!("12:cpu:/docker/{id}\n")] {
            assert_eq!(id_in(&p), Some(id.as_str()), "{p}");
        }
        assert_eq!(id_in("0::/system.slice/nginx.service"), None);
    }

    #[test]
    fn restarts_are_new_ids_under_a_name() {
        let mut r = Restarts::default();
        assert_eq!([r.count("k", "a"), r.count("k", "a"), r.count("k", "b"), r.count("x", "b")], [0, 0, 1, 0]);
    }
}
