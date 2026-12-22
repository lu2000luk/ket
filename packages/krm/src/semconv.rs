//! The metric catalog (26 §4.1, §4.3): every collector and metric with kind, unit, labels, default interval,
//! platforms and its OpenTelemetry semantic-convention status. `krm catalog` prints it; `packages/krm/catalog.json`
//! is the committed copy (a test keeps them equal) that Op `krm_metrics.catalog` serves.
//!
//! Names follow the OTel semantic conventions where one exists, `krm.*` otherwise. System and hardware metrics are
//! still `development` in semconv [verify at each release]; they are kept and flagged.

use serde::Serialize;
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Gauge,
    /// Cumulative and monotonic.
    Counter,
    Histogram,
}

/// Where a name comes from.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Stability {
    /// An OTel semconv name marked stable.
    Stable,
    /// An OTel semconv name still in development (experimental).
    Development,
    /// A Ket name (`krm.*` or a semconv-style name semconv does not define).
    Ket,
}

pub const ALL: &[&str] = &["linux", "macos", "windows", "freebsd"];
const UNIX: &[&str] = &["linux", "macos", "freebsd"];
const LINUX: &[&str] = &["linux"];
const LINUX_FREEBSD: &[&str] = &["linux", "freebsd"];

#[derive(Debug, Clone, Serialize)]
pub struct MetricDef {
    pub name: &'static str,
    pub collector: &'static str,
    pub kind: Kind,
    /// UCUM unit (`By`, `s`, `1`, `Cel`, `{operation}`, …).
    pub unit: &'static str,
    /// Collector labels; every series also carries `monitor`, `host.name` and the monitor's static labels.
    pub labels: &'static [&'static str],
    pub default_interval_ms: u64,
    pub platforms: &'static [&'static str],
    pub stability: Stability,
    pub description: &'static str,
}

/// Default include/exclude for one filter dimension of a collector.
#[derive(Debug, Clone, Serialize)]
pub struct FilterDef {
    pub dimension: &'static str,
    /// Which label the dimension filters.
    pub label: &'static str,
    pub include: &'static [&'static str],
    pub exclude: &'static [&'static str],
}

#[derive(Debug, Clone, Serialize)]
pub struct CollectorDef {
    pub name: &'static str,
    pub default_enabled: bool,
    pub platforms: &'static [&'static str],
    pub filters: &'static [FilterDef],
    /// Upper bound on enumerated things after filters (26 §4.1), 0 = none.
    pub max_items: usize,
    pub description: &'static str,
}

const S10: u64 = 10_000;
const S30: u64 = 30_000;
const S60: u64 = 60_000;

/// Pseudo filesystems excluded by default (26 §4.4).
pub const PSEUDO_FS: &[&str] = &[
    "tmpfs",
    "overlay",
    "proc",
    "sysfs",
    "devtmpfs",
    "squashfs",
    "devpts",
    "cgroup",
    "cgroup2",
    "mqueue",
    "debugfs",
    "tracefs",
    "securityfs",
    "pstore",
    "bpf",
    "autofs",
    "configfs",
    "fusectl",
    "hugetlbfs",
    "binfmt_misc",
    "nsfs",
    "ramfs",
    "efivarfs",
    "selinuxfs",
    "rpc_pipefs",
    "devfs",
    "fdescfs",
    "procfs",
    "linprocfs",
    "linsysfs",
    "nullfs",
];

pub static COLLECTORS: &[CollectorDef] = &[
    CollectorDef {
        name: "cpu",
        default_enabled: true,
        platforms: ALL,
        filters: &[FilterDef { dimension: "cpus", label: "cpu", include: &[], exclude: &[] }],
        max_items: 0,
        description: "CPU utilization total and per core, load, context switches, interrupts, Linux PSI and cgroup limit",
    },
    CollectorDef {
        name: "memory",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "RAM and swap usage, page faults, Linux PSI and cgroup limit",
    },
    CollectorDef {
        name: "disk",
        default_enabled: true,
        platforms: ALL,
        filters: &[
            FilterDef { dimension: "mounts", label: "mountpoint", include: &[], exclude: &[] },
            FilterDef { dimension: "fs_types", label: "type", include: &[], exclude: PSEUDO_FS },
            FilterDef { dimension: "devices", label: "device", include: &[], exclude: &["loop*", "ram*"] },
        ],
        max_items: 256,
        description: "Filesystem usage and inodes per mount; IO bytes, operations, time and queue per device",
    },
    CollectorDef {
        name: "network",
        default_enabled: true,
        platforms: ALL,
        filters: &[FilterDef {
            dimension: "interfaces",
            label: "interface",
            include: &[],
            exclude: &["lo", "lo0", "veth*", "docker*", "br-*", "Loopback Pseudo-Interface*"],
        }],
        max_items: 64,
        description: "Bytes, packets, errors and drops per interface",
    },
    CollectorDef {
        name: "uptime",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "System uptime and boot time",
    },
    CollectorDef {
        name: "temperature",
        default_enabled: true,
        platforms: ALL,
        filters: &[FilterDef { dimension: "sensors", label: "sensor", include: &[], exclude: &[] }],
        max_items: 256,
        description: "Temperature sensors where readable (hwmon, SMC, WMI, dev.cpu.N.temperature)",
    },
    CollectorDef {
        name: "fds",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "System open files and the limit (Windows: handle count)",
    },
    CollectorDef {
        name: "self",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "KRM's own CPU, RSS, collector durations and series counts",
    },
    CollectorDef {
        name: "exec",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: crate::config::custom::MAX_EXEC,
        description: "Commands whose output is read as metrics: a number, JSON, Prometheus text or a Nagios plugin",
    },
    CollectorDef {
        name: "scrape",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: crate::config::custom::MAX_SCRAPE,
        description: "Prometheus, OpenMetrics and JSON endpoints; the scraped series keep their own names",
    },
    CollectorDef {
        name: "checks",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: crate::config::custom::MAX_CHECKS,
        description: "HTTP, TCP, ping, DNS and TLS checks from this machine",
    },
    CollectorDef {
        name: "logs",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "Tailed files, the systemd journal and Windows event channels",
    },
    CollectorDef {
        name: "otlp_local",
        default_enabled: false,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "Local OTLP receiver whose data travels through KRM's buffer",
    },
];

macro_rules! m {
    ($name:expr, $col:expr, $kind:ident, $unit:expr, [$($l:expr),*], $iv:expr, $plat:expr, $stab:ident, $desc:expr) => {
        MetricDef {
            name: $name,
            collector: $col,
            kind: Kind::$kind,
            unit: $unit,
            labels: &[$($l),*],
            default_interval_ms: $iv,
            platforms: $plat,
            stability: Stability::$stab,
            description: $desc,
        }
    };
}

pub static METRICS: &[MetricDef] = &[
    // cpu
    m!(
        "system.cpu.utilization",
        "cpu",
        Gauge,
        "1",
        ["state"],
        S10,
        ALL,
        Development,
        "Share of CPU time per state (user, system, iowait, steal, idle; busy/idle where the OS gives only usage)"
    ),
    m!(
        "krm.cpu.core.utilization",
        "cpu",
        Gauge,
        "1",
        ["cpu", "state"],
        S10,
        ALL,
        Ket,
        "Share of CPU time per logical core and state"
    ),
    m!("system.cpu.logical.count", "cpu", Gauge, "{cpu}", [], S10, ALL, Development, "Logical CPUs"),
    m!("system.cpu.load_average.1m", "cpu", Gauge, "{thread}", [], S10, UNIX, Ket, "Load average over 1 minute"),
    m!("system.cpu.load_average.5m", "cpu", Gauge, "{thread}", [], S10, UNIX, Ket, "Load average over 5 minutes"),
    m!("system.cpu.load_average.15m", "cpu", Gauge, "{thread}", [], S10, UNIX, Ket, "Load average over 15 minutes"),
    m!("system.cpu.context_switches", "cpu", Counter, "{switch}", [], S10, LINUX_FREEBSD, Ket, "Context switches"),
    m!("system.cpu.interrupts", "cpu", Counter, "{interrupt}", [], S10, LINUX_FREEBSD, Ket, "Interrupts"),
    m!(
        "system.cpu.pressure",
        "cpu",
        Gauge,
        "1",
        ["kind", "window"],
        S10,
        LINUX,
        Ket,
        "Linux PSI: share of time tasks stalled on CPU (some/full over avg10/avg60/avg300)"
    ),
    m!(
        "krm.cgroup.cpu.limit",
        "cpu",
        Gauge,
        "{cpu}",
        [],
        S10,
        LINUX,
        Ket,
        "CPU quota of the cgroup KRM runs in (cores); absent when unlimited"
    ),
    // memory
    m!(
        "system.memory.usage",
        "memory",
        Gauge,
        "By",
        ["state"],
        S10,
        ALL,
        Development,
        "Memory per state (used, free, cached, buffers)"
    ),
    m!(
        "system.memory.available",
        "memory",
        Gauge,
        "By",
        [],
        S10,
        ALL,
        Ket,
        "Memory available for new work without swapping"
    ),
    m!("system.memory.limit", "memory", Gauge, "By", [], S10, ALL, Development, "Total physical memory"),
    m!("system.memory.utilization", "memory", Gauge, "1", [], S10, ALL, Development, "Used share of physical memory"),
    m!("system.paging.usage", "memory", Gauge, "By", ["state"], S10, ALL, Development, "Swap used and free"),
    m!("system.paging.utilization", "memory", Gauge, "1", [], S10, ALL, Development, "Used share of swap"),
    m!(
        "system.paging.faults",
        "memory",
        Counter,
        "{fault}",
        ["type"],
        S10,
        LINUX,
        Development,
        "Page faults (minor, major)"
    ),
    m!(
        "system.memory.pressure",
        "memory",
        Gauge,
        "1",
        ["kind", "window"],
        S10,
        LINUX,
        Ket,
        "Linux PSI: share of time tasks stalled on memory"
    ),
    m!(
        "krm.cgroup.memory.limit",
        "memory",
        Gauge,
        "By",
        [],
        S10,
        LINUX,
        Ket,
        "Memory limit of the cgroup KRM runs in; absent when unlimited"
    ),
    m!("krm.cgroup.memory.usage", "memory", Gauge, "By", [], S10, LINUX, Ket, "Memory used by that cgroup"),
    // disk
    m!(
        "system.filesystem.usage",
        "disk",
        Gauge,
        "By",
        ["device", "mountpoint", "type", "state"],
        S30,
        ALL,
        Development,
        "Filesystem space per state (used, free, reserved)"
    ),
    m!(
        "system.filesystem.utilization",
        "disk",
        Gauge,
        "1",
        ["device", "mountpoint", "type"],
        S30,
        ALL,
        Development,
        "Used share of the filesystem"
    ),
    m!(
        "system.filesystem.inodes.usage",
        "disk",
        Gauge,
        "{inode}",
        ["device", "mountpoint", "type", "state"],
        S30,
        UNIX,
        Ket,
        "Inodes used and free"
    ),
    m!(
        "system.disk.io",
        "disk",
        Counter,
        "By",
        ["device", "direction"],
        S10,
        ALL,
        Development,
        "Bytes read and written per device"
    ),
    m!(
        "system.disk.operations",
        "disk",
        Counter,
        "{operation}",
        ["device", "direction"],
        S10,
        LINUX,
        Development,
        "Read and write operations per device"
    ),
    m!("system.disk.io_time", "disk", Counter, "s", ["device"], S10, LINUX, Development, "Time the device was busy"),
    m!(
        "system.disk.pending_operations",
        "disk",
        Gauge,
        "{operation}",
        ["device"],
        S10,
        LINUX,
        Ket,
        "Operations in flight (queue)"
    ),
    // network
    m!(
        "system.network.io",
        "network",
        Counter,
        "By",
        ["interface", "direction"],
        S10,
        ALL,
        Development,
        "Bytes received and transmitted per interface"
    ),
    m!(
        "system.network.packets",
        "network",
        Counter,
        "{packet}",
        ["interface", "direction"],
        S10,
        ALL,
        Development,
        "Packets received and transmitted"
    ),
    m!(
        "system.network.errors",
        "network",
        Counter,
        "{error}",
        ["interface", "direction"],
        S10,
        ALL,
        Development,
        "Receive and transmit errors"
    ),
    m!(
        "system.network.dropped",
        "network",
        Counter,
        "{packet}",
        ["interface", "direction"],
        S10,
        LINUX,
        Development,
        "Dropped packets"
    ),
    // uptime
    m!("system.uptime", "uptime", Gauge, "s", [], S60, ALL, Development, "Time since boot"),
    m!("krm.system.boot_time", "uptime", Gauge, "s", [], S60, ALL, Ket, "Boot time (Unix seconds)"),
    // temperature
    m!("hw.temperature", "temperature", Gauge, "Cel", ["sensor"], S30, ALL, Development, "Sensor temperature"),
    // fds
    m!("krm.fds.open", "fds", Gauge, "{file}", [], S60, ALL, Ket, "Open files system wide (Windows: open handles)"),
    m!("krm.fds.max", "fds", Gauge, "{file}", [], S60, LINUX_FREEBSD, Ket, "System open file limit"),
    // self
    m!("krm.self.cpu.utilization", "self", Gauge, "1", [], S30, ALL, Ket, "KRM's CPU use (share of one core)"),
    m!("krm.self.memory.rss", "self", Gauge, "By", [], S30, ALL, Ket, "KRM's resident memory"),
    m!(
        "krm.collector.duration",
        "self",
        Gauge,
        "s",
        ["collector"],
        S30,
        ALL,
        Ket,
        "Duration of each collector's last run"
    ),
    m!(
        "krm.collector.deadline_misses",
        "self",
        Counter,
        "{miss}",
        ["collector"],
        S30,
        ALL,
        Ket,
        "Runs that missed their deadline"
    ),
    m!("krm.series.active", "self", Gauge, "{series}", [], S30, ALL, Ket, "Series counted against max_series"),
    m!("krm.series.dropped", "self", Counter, "{series}", [], S30, ALL, Ket, "New series dropped at the cap"),
    m!("krm.points.collected", "self", Counter, "{point}", [], S30, ALL, Ket, "Points produced by collectors"),
    m!(
        "krm.batches.sent",
        "self",
        Counter,
        "{batch}",
        [],
        S30,
        ALL,
        Ket,
        "Batches (and halves) Ket or the collector accepted"
    ),
    m!("krm.batches.resent", "self", Counter, "{batch}", [], S30, ALL, Ket, "Buffered batches resent and settled"),
    m!("krm.send.errors", "self", Counter, "{error}", [], S30, ALL, Ket, "Failed or refused sends"),
    m!("krm.buffer.bytes", "self", Gauge, "By", [], S30, ALL, Ket, "Offline buffer size on disk"),
    m!("krm.buffer.batches", "self", Gauge, "{batch}", [], S30, ALL, Ket, "Batches waiting in the offline buffer"),
    m!(
        "krm.buffer.dropped_batches",
        "self",
        Counter,
        "{batch}",
        [],
        S30,
        ALL,
        Ket,
        "Batches the buffer dropped at its cap"
    ),
    m!("krm.buffer.dropped_points", "self", Counter, "{point}", [], S30, ALL, Ket, "Points in the dropped batches"),
    m!(
        "krm.exec.up",
        "exec",
        Gauge,
        "{up}",
        ["exec"],
        S60,
        ALL,
        Ket,
        "1 when the command exited 0 and its output was read (Nagios: exited 0, 1 or 2)"
    ),
    m!("krm.exec.exit_code", "exec", Gauge, "{code}", ["exec"], S60, ALL, Ket, "Exit code of the last run"),
    m!("krm.exec.duration", "exec", Gauge, "s", ["exec"], S60, ALL, Ket, "How long the last run took"),
    m!(
        "krm.exec.value",
        "exec",
        Gauge,
        "{value}",
        ["exec"],
        S60,
        ALL,
        Ket,
        "The number the command printed, unless the command names its own metric"
    ),
    m!(
        "krm.exec.state",
        "exec",
        Gauge,
        "{state}",
        ["exec"],
        S60,
        ALL,
        Ket,
        "Nagios state: 0 ok, 1 warning, 2 critical, 3 unknown"
    ),
    m!(
        "krm.scrape.up",
        "scrape",
        Gauge,
        "{up}",
        ["scrape.target", "scrape.url"],
        S30,
        ALL,
        Ket,
        "1 when the last scrape was read"
    ),
    m!(
        "krm.scrape.duration",
        "scrape",
        Gauge,
        "s",
        ["scrape.target", "scrape.url"],
        S30,
        ALL,
        Ket,
        "How long the last scrape took"
    ),
    m!(
        "krm.scrape.samples",
        "scrape",
        Gauge,
        "{sample}",
        ["scrape.target", "scrape.url"],
        S30,
        ALL,
        Ket,
        "Samples kept from the last scrape, after relabeling"
    ),
    m!(
        "krm.check.up",
        "checks",
        Gauge,
        "{up}",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "1 while the check passes; 0 after fail_after failures in a row"
    ),
    m!(
        "krm.check.duration",
        "checks",
        Gauge,
        "s",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "How long the last run took in total"
    ),
    m!(
        "krm.check.status_code",
        "checks",
        Gauge,
        "{code}",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "HTTP status of the last response"
    ),
    m!(
        "krm.check.dns.duration",
        "checks",
        Gauge,
        "s",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "Name lookup time (http, tcp, tls), or the query time of a dns check"
    ),
    m!("krm.check.connect.duration", "checks", Gauge, "s", ["check", "kind"], S60, ALL, Ket, "TCP connect time"),
    m!("krm.check.tls.duration", "checks", Gauge, "s", ["check", "kind"], S60, ALL, Ket, "TLS handshake time"),
    m!(
        "krm.check.first_byte.duration",
        "checks",
        Gauge,
        "s",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "Time from the HTTP request to its response headers"
    ),
    m!(
        "krm.check.tls.days_left",
        "checks",
        Gauge,
        "d",
        ["check", "kind", "issuer"],
        S60,
        ALL,
        Ket,
        "Days until the server certificate expires; negative once it has"
    ),
    m!(
        "krm.check.tls.valid",
        "checks",
        Gauge,
        "{valid}",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "1 when the certificate chain is trusted and matches the name"
    ),
    m!(
        "krm.check.dns.answers",
        "checks",
        Gauge,
        "{record}",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "Records in the DNS answer"
    ),
    m!("krm.check.ping.rtt.min", "checks", Gauge, "s", ["check", "kind"], S60, ALL, Ket, "Shortest round trip"),
    m!("krm.check.ping.rtt.avg", "checks", Gauge, "s", ["check", "kind"], S60, ALL, Ket, "Average round trip"),
    m!("krm.check.ping.rtt.max", "checks", Gauge, "s", ["check", "kind"], S60, ALL, Ket, "Longest round trip"),
    m!(
        "krm.check.ping.loss",
        "checks",
        Gauge,
        "1",
        ["check", "kind"],
        S60,
        ALL,
        Ket,
        "Share of echo requests without a reply"
    ),
    m!("krm.logs.records", "logs", Counter, "{record}", ["log"], S30, ALL, Ket, "Log records sent"),
    m!("krm.logs.bytes", "logs", Counter, "By", ["log"], S30, ALL, Ket, "Log bytes read"),
    m!(
        "krm.logs.filtered",
        "logs",
        Counter,
        "{record}",
        ["log"],
        S30,
        ALL,
        Ket,
        "Records dropped by include and exclude"
    ),
    m!("krm.logs.lag", "logs", Gauge, "By", ["log"], S30, ALL, Ket, "Bytes in the files not read yet"),
    m!(
        "krm.otlp_local.received",
        "otlp_local",
        Counter,
        "{item}",
        ["signal"],
        S30,
        ALL,
        Ket,
        "Spans, log records and metrics received"
    ),
    m!(
        "krm.otlp_local.refused",
        "otlp_local",
        Counter,
        "{request}",
        ["signal"],
        S30,
        ALL,
        Ket,
        "Requests refused (malformed, too large, or no room)"
    ),
];

pub fn collector(name: &str) -> Option<&'static CollectorDef> {
    COLLECTORS.iter().find(|c| c.name == name)
}

pub fn metric(name: &str) -> Option<&'static MetricDef> {
    METRICS.iter().find(|m| m.name == name)
}

pub fn metrics_of(collector: &str) -> impl Iterator<Item = &'static MetricDef> + '_ {
    METRICS.iter().filter(move |m| m.collector == collector)
}

/// Prometheus name per the OTel → Prometheus rules of 21 §5.3.4: `.` → `_`, a unit suffix, `_total` for counters
/// (`system.cpu.utilization` → `system_cpu_utilization_ratio`).
pub fn prom_name(name: &str, kind: Kind, unit: &str) -> String {
    let mut out: String = name.chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
    let suffix = match unit {
        "By" => Some("bytes"),
        "s" => Some("seconds"),
        "d" => Some("days"),
        "ms" => Some("milliseconds"),
        "Cel" => Some("celsius"),
        "Hz" => Some("hertz"),
        "%" => Some("percent"),
        "1" if kind == Kind::Gauge => Some("ratio"),
        _ => None, // `{annotation}` units carry no suffix
    };
    if let Some(s) = suffix
        && !out.ends_with(&format!("_{s}"))
    {
        out.push('_');
        out.push_str(s);
    }
    if kind == Kind::Counter && !out.ends_with("_total") {
        out.push_str("_total");
    }
    out
}

/// The published catalog (`catalog.json`).
pub fn catalog_json() -> Value {
    let metrics: Vec<Value> = METRICS
        .iter()
        .map(|m| {
            let mut v = serde_json::to_value(m).expect("metric def serializes");
            v["prometheus"] = json!(prom_name(m.name, m.kind, m.unit));
            v
        })
        .collect();
    json!({
        "version": 1,
        "common_labels": ["monitor", "host.name"],
        "collectors": COLLECTORS,
        "metrics": metrics,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn prometheus_names() {
        assert_eq!(prom_name("system.cpu.utilization", Kind::Gauge, "1"), "system_cpu_utilization_ratio");
        assert_eq!(prom_name("system.network.io", Kind::Counter, "By"), "system_network_io_bytes_total");
        assert_eq!(prom_name("system.disk.operations", Kind::Counter, "{operation}"), "system_disk_operations_total");
        assert_eq!(prom_name("hw.temperature", Kind::Gauge, "Cel"), "hw_temperature_celsius");
        assert_eq!(prom_name("system.cpu.load_average.1m", Kind::Gauge, "{thread}"), "system_cpu_load_average_1m");
        assert_eq!(prom_name("system.uptime", Kind::Gauge, "s"), "system_uptime_seconds");
    }

    #[test]
    fn catalog_is_consistent() {
        let mut names = HashSet::new();
        for m in METRICS {
            assert!(names.insert(m.name), "duplicate metric {}", m.name);
            assert!(collector(m.collector).is_some(), "{} names unknown collector {}", m.name, m.collector);
            assert!((100..=3_600_000).contains(&m.default_interval_ms), "{}", m.name);
            assert!(m.platforms.iter().all(|p| ALL.contains(p)), "{}", m.name);
            for l in m.labels {
                assert!(!["monitor", "host.name"].contains(l), "{} redefines a common label", m.name);
            }
        }
        for c in COLLECTORS {
            assert!(metrics_of(c.name).next().is_some(), "collector {} has no metrics", c.name);
            for f in c.filters {
                assert!(
                    metrics_of(c.name).any(|m| m.labels.contains(&f.label)),
                    "filter {} of {} names a label no metric has",
                    f.dimension,
                    c.name
                );
            }
        }
        let prom: HashSet<String> = METRICS.iter().map(|m| prom_name(m.name, m.kind, m.unit)).collect();
        assert_eq!(prom.len(), METRICS.len(), "two metrics map to one Prometheus name");
    }
}
