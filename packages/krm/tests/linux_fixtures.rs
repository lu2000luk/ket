//! Host collectors against recorded Linux `/proc`, `/sys` and cgroup v1/v2 trees read through `host_root`
//! (26 §20). Runs on every OS: the Linux readers are plain file parsers.

mod common;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use common::*;
use krm::collect::host::FsUsage;
use krm::collect::linux::LinuxHost;
use krm::collect::selfmon::Stats;
use krm::collect::{self, CollectError, Collector, Due, Host};
use krm::config::ServerConfig;
use krm::{scheduler, semconv};
use serde_json::json;

fn host_at(root: PathBuf) -> Arc<dyn Host> {
    let src = std::fs::read_to_string(root.join("statfs.json")).unwrap();
    let statfs: BTreeMap<String, FsUsage> = serde_json::from_str(&src).unwrap();
    let r = root.clone();
    Arc::new(LinuxHost::new(
        root,
        Box::new(move |p: &Path| {
            let rel = p.strip_prefix(&r).unwrap().to_string_lossy().replace('\\', "/");
            statfs.get(&format!("/{rel}")).cloned().ok_or_else(|| CollectError::Unavailable("not recorded".into()))
        }),
    ))
}

fn host(case: &str) -> Arc<dyn Host> {
    host_at(fixture(&format!("linux/{case}")))
}

fn collector(
    name: &str,
    cfg: serde_json::Value,
    host: Arc<dyn Host>,
) -> (Box<dyn Collector>, krm::config::server::ResolvedCollector) {
    let rc = resolved(name, cfg);
    (collect::build(&rc, host, Arc::new(Stats::default())), rc)
}

#[test]
fn cpu_shares_from_two_readings() {
    let root = copy_tree(&fixture("linux/bare-metal"));
    let (mut c, rc) = collector("cpu", json!({}), host_at(root.clone()));
    let first = run(c.as_mut(), &rc);
    assert_eq!(count(&first, "system.cpu.utilization", &[]), 0, "shares need two readings");
    assert_eq!(value(&first, "system.cpu.load_average.1m", &[]), 0.52);
    assert_eq!(value(&first, "system.cpu.logical.count", &[]), 2.0);

    std::fs::copy(fixture("linux/bare-metal.t1/proc/stat"), root.join("proc/stat")).unwrap();
    let s = run(c.as_mut(), &rc);
    for (state, want) in [("user", 0.3), ("system", 0.1), ("iowait", 0.05), ("steal", 0.05), ("idle", 0.5)] {
        assert!(close(value(&s, "system.cpu.utilization", &[("state", state)]), want), "{state}");
    }
    assert!(close(value(&s, "krm.cpu.core.utilization", &[("cpu", "0"), ("state", "user")]), 0.4));
    assert!(close(value(&s, "krm.cpu.core.utilization", &[("cpu", "1"), ("state", "idle")]), 0.6));
    assert_eq!(value(&s, "system.cpu.context_switches", &[]), 7655321.0);
    assert_eq!(value(&s, "system.cpu.interrupts", &[]), 1235567.0);
    assert!(close(value(&s, "system.cpu.pressure", &[("kind", "some"), ("window", "avg10")]), 0.015));
    assert_eq!(count(&s, "system.cpu.pressure", &[("kind", "full")]), 3);
    assert_eq!(count(&s, "krm.cgroup.cpu.limit", &[]), 0, "the host's root cgroup has no quota");
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn cpu_filter_and_disabled_metric() {
    let root = copy_tree(&fixture("linux/bare-metal"));
    let cfg = json!({"collectors": {"cpu": {
        "filters": {"cpus": {"include": ["1"]}},
        "metrics": {"system.cpu.pressure": {"enabled": false}}
    }}});
    let (mut c, rc) = collector("cpu", cfg, host_at(root.clone()));
    run(c.as_mut(), &rc);
    std::fs::copy(fixture("linux/bare-metal.t1/proc/stat"), root.join("proc/stat")).unwrap();
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "krm.cpu.core.utilization", "cpu"), vec!["1"]);
    assert_eq!(count(&s, "system.cpu.pressure", &[]), 0);
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn memory_on_bare_metal() {
    let (mut c, rc) = collector("memory", json!({}), host("bare-metal"));
    let s = run(c.as_mut(), &rc);
    let kib = 1024.0;
    assert_eq!(value(&s, "system.memory.usage", &[("state", "used")]), 9_472_000.0 * kib);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "free")]), 2_048_000.0 * kib);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "cached")]), 4_352_000.0 * kib);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "buffers")]), 512_000.0 * kib);
    assert_eq!(value(&s, "system.memory.available", &[]), 8_192_000.0 * kib);
    assert_eq!(value(&s, "system.memory.limit", &[]), 16_384_000.0 * kib);
    assert!(close(value(&s, "system.memory.utilization", &[]), 0.5));
    assert_eq!(value(&s, "system.paging.usage", &[("state", "used")]), 1_048_576.0 * kib);
    assert!(close(value(&s, "system.paging.utilization", &[]), 0.5));
    assert_eq!(value(&s, "system.paging.faults", &[("type", "minor")]), 997_500.0);
    assert_eq!(value(&s, "system.paging.faults", &[("type", "major")]), 2_500.0);
    assert!(close(value(&s, "system.memory.pressure", &[("kind", "full"), ("window", "avg10")]), 0.001));
    assert_eq!(count(&s, "krm.cgroup.memory.limit", &[]), 0);
}

#[test]
fn disk_usage_io_and_default_filters() {
    let (mut c, rc) = collector("disk", json!({}), host("bare-metal"));
    let s = run(c.as_mut(), &rc);
    // pseudo filesystems, overlay and squashfs are filtered; a zero-size mount is skipped
    assert_eq!(label_values(&s, "system.filesystem.usage", "mountpoint"), vec!["/", "/data"]);
    let root = [("mountpoint", "/")];
    assert_eq!(value(&s, "system.filesystem.usage", &[root[0], ("state", "used")]), 600_000.0);
    assert_eq!(value(&s, "system.filesystem.usage", &[root[0], ("state", "free")]), 350_000.0);
    assert_eq!(value(&s, "system.filesystem.usage", &[root[0], ("state", "reserved")]), 50_000.0);
    assert!(close(value(&s, "system.filesystem.utilization", &root), 600_000.0 / 950_000.0));
    assert_eq!(value(&s, "system.filesystem.inodes.usage", &[root[0], ("state", "used")]), 400.0);
    assert_eq!(
        value(
            &s,
            "system.filesystem.utilization",
            &[("mountpoint", "/data"), ("device", "/dev/sdb1"), ("type", "xfs")]
        ),
        0.25
    );
    // loop devices are excluded by default
    assert_eq!(label_values(&s, "system.disk.io", "device"), vec!["nvme0n1", "nvme0n1p2", "sdb"]);
    let d = ("device", "nvme0n1");
    assert_eq!(value(&s, "system.disk.io", &[d, ("direction", "read")]), 20_000.0 * 512.0);
    assert_eq!(value(&s, "system.disk.io", &[d, ("direction", "write")]), 40_000.0 * 512.0);
    assert_eq!(value(&s, "system.disk.operations", &[d, ("direction", "write")]), 2_000.0);
    assert_eq!(value(&s, "system.disk.io_time", &[d]), 1.2);
    assert_eq!(value(&s, "system.disk.pending_operations", &[d]), 3.0);
}

#[test]
fn disk_filters_and_due_metrics() {
    let cfg = json!({"collectors": {"disk": {"filters": {
        "mounts": {"include": ["/data*", "/mnt/*"]},
        "devices": {"include": ["/sd[a-z]/"], "exclude": []}
    }}}});
    let (mut c, rc) = collector("disk", cfg, host("bare-metal"));
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "system.filesystem.usage", "mountpoint"), vec!["/data"]);
    assert_eq!(label_values(&s, "system.disk.io", "device"), vec!["sdb"]);

    // only IO due: no filesystem reads at all
    let mut out = Vec::new();
    c.collect(&Due::from_names(["system.disk.io"]), &mut out).unwrap();
    assert_eq!(count(&out, "system.filesystem.usage", &[]), 0);
    assert_eq!(count(&out, "system.disk.operations", &[]), 0);
    assert_eq!(count(&out, "system.disk.io", &[]), 2);
}

#[test]
fn network_excludes_loopback_and_bridges() {
    let (mut c, rc) = collector("network", json!({}), host("bare-metal"));
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "system.network.io", "interface"), vec!["eth0"]);
    let e = ("interface", "eth0");
    assert_eq!(value(&s, "system.network.io", &[e, ("direction", "receive")]), 5_000_000.0);
    assert_eq!(value(&s, "system.network.packets", &[e, ("direction", "transmit")]), 3_000.0);
    assert_eq!(value(&s, "system.network.errors", &[e, ("direction", "receive")]), 1.0);
    assert_eq!(value(&s, "system.network.dropped", &[e, ("direction", "transmit")]), 3.0);
}

#[test]
fn uptime_temperature_fds() {
    let h = host("bare-metal");
    let (mut c, rc) = collector("uptime", json!({}), h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "system.uptime", &[]), 123_456.78);
    assert_eq!(value(&s, "krm.system.boot_time", &[]), 1_733_400_000.0);

    let (mut c, rc) = collector("temperature", json!({}), h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(
        label_values(&s, "hw.temperature", "sensor"),
        vec!["coretemp/Core 0", "coretemp/Package id 0", "nvme/temp1"]
    );
    assert_eq!(value(&s, "hw.temperature", &[("sensor", "nvme/temp1")]), 38.85);

    let (mut c, rc) = collector(
        "temperature",
        json!({"collectors": {"temperature":
        {"filters": {"sensors": {"exclude": ["coretemp/*"]}}}}}),
        h.clone(),
    );
    assert_eq!(label_values(&run(c.as_mut(), &rc), "hw.temperature", "sensor"), vec!["nvme/temp1"]);

    let (mut c, rc) = collector("fds", json!({}), h);
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "krm.fds.open", &[]), 2048.0);
    assert_eq!(value(&s, "krm.fds.max", &[]), 9_223_372_036_854_775_807.0);
}

#[test]
fn container_on_cgroup_v2() {
    let h = host("container-cgv2");
    let (mut c, rc) = collector("cpu", json!({}), h.clone());
    assert_eq!(value(&run(c.as_mut(), &rc), "krm.cgroup.cpu.limit", &[]), 1.5);
    let (mut c, rc) = collector("memory", json!({}), h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "krm.cgroup.memory.limit", &[]), 536_870_912.0);
    assert_eq!(value(&s, "krm.cgroup.memory.usage", &[]), 104_857_600.0);
    assert_eq!(count(&s, "system.memory.pressure", &[]), 0, "no PSI files");
    assert_eq!(count(&s, "system.paging.utilization", &[]), 0, "no swap");
    let (mut c, rc) = collector("temperature", json!({}), h.clone());
    assert_eq!(value(&run(c.as_mut(), &rc), "hw.temperature", &[("sensor", "thermal/x86_pkg_temp")]), 51.0);
    let (mut c, rc) = collector("disk", json!({}), h.clone());
    assert_eq!(label_values(&run(c.as_mut(), &rc), "system.filesystem.usage", "mountpoint"), vec!["/etc/hosts"]);
    let (mut c, rc) = collector("network", json!({}), h);
    assert_eq!(
        value(&run(c.as_mut(), &rc), "system.network.io", &[("interface", "eth0"), ("direction", "receive")]),
        900.0
    );
}

#[test]
fn container_on_cgroup_v1() {
    let h = host("container-cgv1");
    let (mut c, rc) = collector("cpu", json!({}), h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "krm.cgroup.cpu.limit", &[]), 2.0);
    assert_eq!(count(&s, "system.cpu.load_average.1m", &[]), 0, "no loadavg file");
    let (mut c, rc) = collector("memory", json!({}), h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "krm.cgroup.memory.limit", &[]), 1_073_741_824.0);
    assert_eq!(value(&s, "krm.cgroup.memory.usage", &[]), 52_428_800.0);
    let (mut c, _) = collector("temperature", json!({}), h.clone());
    let err = c.collect(&Due::from_names(["hw.temperature"]), &mut Vec::new()).unwrap_err();
    assert!(matches!(err, CollectError::Unavailable(_)), "{err}");
    let (mut c, rc) = collector("disk", json!({}), h);
    assert!(run(c.as_mut(), &rc).is_empty());
}

#[test]
fn pipeline_end_to_end_on_a_fixture() {
    // the containers collector would ask this machine's real engine
    let cfg = json!({"labels": {"role": "web"}, "collectors": {"containers": {"enabled": false}}});
    let cfg: ServerConfig = serde_json::from_value(cfg).unwrap();
    let (points, results) = scheduler::run_once(&cfg, None, host("bare-metal"), Duration::ZERO);
    for (name, r) in &results {
        // not in this recording: tests/collectors.rs has them
        let elsewhere = ["processes", "gpu", "battery", "systemd", "windows_services", "tcp"].contains(name);
        assert!(r.is_ok() || *name == "self" || elsewhere, "{name}: {r:?}");
    }
    assert!(!points.is_empty());
    for p in &points {
        let m = semconv::metric(&p.series.name).unwrap_or_else(|| panic!("{} not in the catalog", p.series.name));
        assert!(m.platforms.contains(&"linux"), "{} emitted on Linux but not listed for it", m.name);
        assert_eq!(p.series.kind, m.kind);
        let keys: Vec<&str> = p.series.labels.iter().map(|(k, _)| k.as_str()).collect();
        for l in m.labels.iter().filter(|l| !["cpu", "kind", "window"].contains(l)) {
            assert!(keys.contains(l), "{} lacks label {l}: {keys:?}", m.name);
        }
        assert!(keys.contains(&"monitor") && keys.contains(&"host.name") && keys.contains(&"role"));
        assert!(
            keys.iter().all(|k| *k == "monitor" || *k == "host.name" || *k == "role" || m.labels.contains(k)),
            "{} carries a label the catalog does not list: {keys:?}",
            m.name
        );
    }
}
