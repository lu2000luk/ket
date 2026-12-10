//! FreeBSD sysctl dumps and trait-mocked Windows and macOS readings (26 §20).

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use common::*;
use krm::collect::freebsd::{FreeBsdHost, SysctlDump};
use krm::collect::host::RecordedHost;
use krm::collect::selfmon::Stats;
use krm::collect::{self, CollectError, Collector, Due, Host};
use serde_json::json;

fn freebsd() -> Arc<dyn Host> {
    let dumps: Vec<String> = ["t0", "t1"]
        .iter()
        .map(|t| std::fs::read_to_string(fixture(&format!("freebsd/14.1-amd64.{t}.txt"))).unwrap())
        .collect();
    let calls = Arc::new(AtomicUsize::new(0));
    Arc::new(FreeBsdHost::new(
        Box::new(move || {
            // the first cpu read uses t0, every later read t1
            let i = calls.fetch_add(1, Ordering::SeqCst).min(1);
            Ok(SysctlDump::parse(&dumps[i]))
        }),
        Box::new(|| 1_733_400_000 + 3600),
        None,
    ))
}

fn build(name: &str, host: Arc<dyn Host>) -> (Box<dyn Collector>, krm::config::server::ResolvedCollector) {
    let rc = resolved(name, json!({}));
    (collect::build(&rc, host, Arc::new(Stats::default())), rc)
}

#[test]
fn freebsd_cpu_and_basics() {
    let (mut c, rc) = build("cpu", freebsd());
    let first = run(c.as_mut(), &rc);
    assert_eq!(count(&first, "system.cpu.utilization", &[]), 0);
    let s = run(c.as_mut(), &rc);
    for (state, want) in [("user", 0.2), ("system", 0.15), ("idle", 0.65), ("iowait", 0.0), ("steal", 0.0)] {
        assert!(close(value(&s, "system.cpu.utilization", &[("state", state)]), want), "{state}");
    }
    assert!(close(value(&s, "krm.cpu.core.utilization", &[("cpu", "1"), ("state", "system")]), 0.15));
    assert_eq!(value(&s, "system.cpu.load_average.15m", &[]), 0.3);
    assert_eq!(value(&s, "system.cpu.context_switches", &[]), 123_456.0);
    assert_eq!(value(&s, "system.cpu.logical.count", &[]), 2.0);

    let h = freebsd();
    let (mut c, rc) = build("memory", h.clone());
    let s = run(c.as_mut(), &rc);
    let page = 4096.0;
    assert_eq!(value(&s, "system.memory.limit", &[]), 8_589_934_592.0);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "free")]), 500_000.0 * page);
    assert_eq!(value(&s, "system.memory.available", &[]), 800_000.0 * page);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "cached")]), 301_000.0 * page);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "buffers")]), 104_857_600.0);
    assert_eq!(count(&s, "system.paging.usage", &[]), 0, "swap use needs kvm (sysinfo), not recorded");

    let (mut c, rc) = build("uptime", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "system.uptime", &[]), 3600.0);
    assert_eq!(value(&s, "krm.system.boot_time", &[]), 1_733_400_000.0);

    let (mut c, rc) = build("temperature", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "hw.temperature", &[("sensor", "cpu1")]), 47.5);
    assert_eq!(label_values(&s, "hw.temperature", "sensor"), vec!["cpu0", "cpu1"]);

    let (mut c, rc) = build("fds", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!((value(&s, "krm.fds.open", &[]), value(&s, "krm.fds.max", &[])), (812.0, 98_304.0));

    let (mut c, _) = build("disk", h);
    let err = c.collect(&Due::from_names(["system.filesystem.usage", "system.disk.io"]), &mut Vec::new()).unwrap_err();
    assert!(matches!(err, CollectError::Unavailable(_)));
}

fn recorded(rel: &str) -> Arc<RecordedHost> {
    Arc::new(RecordedHost::from_json(&std::fs::read_to_string(fixture(rel)).unwrap()).unwrap())
}

#[test]
fn windows_recorded() {
    let h = recorded("windows/server2022.json");
    let (mut cpu, rc) = build("cpu", h.clone());
    let first = run(cpu.as_mut(), &rc);
    assert_eq!(count(&first, "system.cpu.utilization", &[]), 0, "GetSystemTimes needs two readings");
    assert_eq!(value(&first, "krm.cpu.core.utilization", &[("cpu", "1"), ("state", "busy")]), 0.2);
    assert_eq!(count(&first, "system.cpu.load_average.1m", &[]), 0, "no load average on Windows");
    h.advance();
    let s = run(cpu.as_mut(), &rc);
    assert!(close(value(&s, "system.cpu.utilization", &[("state", "user")]), 0.3));
    assert!(close(value(&s, "system.cpu.utilization", &[("state", "system")]), 0.1));
    assert!(close(value(&s, "system.cpu.utilization", &[("state", "idle")]), 0.6));
    assert_eq!(value(&s, "krm.cpu.core.utilization", &[("cpu", "0"), ("state", "busy")]), 0.35);

    let (mut c, rc) = build("memory", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "system.memory.usage", &[("state", "cached")]), 2_147_483_648.0);
    assert!(close(value(&s, "system.memory.utilization", &[]), 0.625));
    assert_eq!(value(&s, "system.paging.usage", &[("state", "used")]), 1_073_741_824.0);

    let (mut c, rc) = build("disk", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "system.filesystem.usage", "mountpoint"), vec!["C:\\", "D:\\"]);
    assert!(close(value(&s, "system.filesystem.utilization", &[("mountpoint", "C:\\")]), 0.75));
    assert_eq!(count(&s, "system.filesystem.inodes.usage", &[]), 0);
    assert_eq!(value(&s, "system.disk.io", &[("device", "Windows"), ("direction", "write")]), 2_000_000.0);

    let (mut c, rc) = build("network", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "system.network.io", "interface"), vec!["Ethernet"]);
    assert_eq!(value(&s, "system.network.io", &[("direction", "receive")]), 20_000.0);
    assert_eq!(count(&s, "system.network.dropped", &[]), 0);

    let (mut c, rc) = build("fds", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(value(&s, "krm.fds.open", &[]), 85_000.0);
    assert_eq!(count(&s, "krm.fds.max", &[]), 0);

    let (mut c, _) = build("temperature", h);
    assert!(c.collect(&Due::from_names(["hw.temperature"]), &mut Vec::new()).is_err());
}

#[test]
fn macos_recorded() {
    let h = recorded("macos/sonoma-arm64.json");
    let (mut cpu, rc) = build("cpu", h.clone());
    let s = run(cpu.as_mut(), &rc);
    assert_eq!(value(&s, "system.cpu.utilization", &[("state", "busy")]), 0.2);
    assert!(close(value(&s, "system.cpu.utilization", &[("state", "idle")]), 0.8));
    assert_eq!(label_values(&s, "krm.cpu.core.utilization", "cpu"), vec!["0", "1", "2", "3"]);
    assert_eq!(value(&s, "system.cpu.load_average.1m", &[]), 2.5);

    let (mut c, rc) = build("disk", h.clone());
    let s = run(c.as_mut(), &rc);
    assert_eq!(label_values(&s, "system.filesystem.usage", "mountpoint"), vec!["/"], "devfs is filtered");
    assert_eq!(value(&s, "system.filesystem.inodes.usage", &[("state", "used")]), 2_452_880.0);

    let (mut c, rc) = build("network", h.clone());
    assert_eq!(label_values(&run(c.as_mut(), &rc), "system.network.io", "interface"), vec!["en0"]);

    let (mut c, rc) = build("temperature", h.clone());
    assert_eq!(value(&run(c.as_mut(), &rc), "hw.temperature", &[("sensor", "PMU tdie1")]), 48.5);

    let (mut c, rc) = build("fds", h);
    let s = run(c.as_mut(), &rc);
    assert_eq!((value(&s, "krm.fds.open", &[]), value(&s, "krm.fds.max", &[])), (4500.0, 245_760.0));
}
