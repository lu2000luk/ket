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
const S15: u64 = 15_000;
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
        name: "runtimes",
        default_enabled: true,
        platforms: ALL,
        filters: &[],
        max_items: 0,
        description: "Language runtimes: detection, and the runtimes[] targets (JVM, Node.js, Python, Go, .NET, BEAM, Ruby, PHP-FPM)",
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

/// A metric of a runtime target: they share the collector, the interval (each target has its own) and four labels.
macro_rules! rt {
    ($name:expr, $kind:ident, $unit:expr, [$($l:expr),*], $stab:ident, $desc:expr) => {
        m!(
            $name,
            "runtimes",
            $kind,
            $unit,
            ["runtime", "target", "process.pid", "service.name" $(, $l)*],
            S15,
            ALL,
            $stab,
            $desc
        )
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
    // runtimes (26 §6)
    rt!(
        "krm.runtime.up",
        Gauge,
        "1",
        [],
        Ket,
        "1 while the target was read: its process runs and its method answers (with `auto`, a running process is enough)"
    ),
    rt!(
        "krm.runtime.cpu.utilization",
        Gauge,
        "1",
        [],
        Ket,
        "CPU time the process used, as a share of all logical CPUs"
    ),
    rt!("krm.runtime.memory.usage", Gauge, "By", [], Ket, "Resident memory of the process"),
    rt!(
        "krm.runtime.memory.heap",
        Gauge,
        "By",
        [],
        Ket,
        "Memory the runtime manages that is in use: the heap of the JVM, V8, Go and .NET, all of a BEAM node's memory"
    ),
    rt!("krm.runtime.thread.count", Gauge, "{thread}", [], Ket, "Operating system threads of the process"),
    rt!(
        "krm.runtime.open_file_descriptor.count",
        Gauge,
        "{file}",
        [],
        Ket,
        "Open files (Windows: handles) of the process"
    ),
    rt!("krm.runtime.uptime", Gauge, "s", [], Ket, "Time since the process started"),
    rt!(
        "krm.runtime.process.count",
        Gauge,
        "{process}",
        [],
        Ket,
        "Processes counted into this one: 1, or the master and workers of a PHP-FPM pool"
    ),
    rt!(
        "jvm.memory.used",
        Gauge,
        "By",
        ["jvm.memory.type", "jvm.memory.pool.name"],
        Stable,
        "JVM memory in use per pool"
    ),
    rt!(
        "jvm.memory.committed",
        Gauge,
        "By",
        ["jvm.memory.type", "jvm.memory.pool.name"],
        Stable,
        "JVM memory guaranteed to be available per pool"
    ),
    rt!(
        "jvm.memory.limit",
        Gauge,
        "By",
        ["jvm.memory.type", "jvm.memory.pool.name"],
        Stable,
        "Most memory a pool can get"
    ),
    rt!("jvm.gc.collections", Counter, "{collection}", ["jvm.gc.name"], Ket, "Garbage collections per collector"),
    rt!("jvm.gc.duration", Counter, "s", ["jvm.gc.name"], Stable, "Time spent in garbage collections per collector"),
    rt!("jvm.thread.count", Gauge, "{thread}", [], Stable, "Live JVM threads"),
    rt!("jvm.thread.daemon.count", Gauge, "{thread}", [], Ket, "Live daemon threads"),
    rt!("jvm.thread.peak", Gauge, "{thread}", [], Ket, "Most threads alive at once since the JVM started"),
    rt!("jvm.thread.started", Counter, "{thread}", [], Ket, "Threads started"),
    rt!("jvm.class.count", Gauge, "{class}", [], Stable, "Classes loaded now"),
    rt!("jvm.class.loaded", Counter, "{class}", [], Stable, "Classes loaded since the JVM started"),
    rt!("jvm.class.unloaded", Counter, "{class}", [], Stable, "Classes unloaded since the JVM started"),
    rt!(
        "jvm.cpu.recent_utilization",
        Gauge,
        "1",
        [],
        Stable,
        "Recent CPU use of the JVM process, as a share of all logical CPUs"
    ),
    rt!("jvm.safepoint.count", Counter, "{safepoint}", [], Ket, "Safepoints reached"),
    rt!("jvm.safepoint.duration", Counter, "s", [], Ket, "Time the JVM was stopped at safepoints"),
    rt!("jvm.compilation.duration", Counter, "s", [], Ket, "Time spent compiling bytecode"),
    rt!("v8js.memory.heap.used", Gauge, "By", ["v8js.heap.space.name"], Development, "V8 heap in use per space"),
    rt!("v8js.memory.heap.limit", Gauge, "By", ["v8js.heap.space.name"], Development, "V8 heap allocated per space"),
    rt!("v8js.gc.duration", Counter, "s", ["v8js.gc.type"], Development, "Time spent in garbage collections by kind"),
    rt!("v8js.gc.collections", Counter, "{collection}", ["v8js.gc.type"], Ket, "Garbage collections by kind"),
    rt!("nodejs.memory.external", Gauge, "By", [], Ket, "Memory of C++ objects bound to JavaScript ones"),
    rt!("nodejs.eventloop.delay.p50", Gauge, "s", [], Development, "Median event loop delay"),
    rt!("nodejs.eventloop.delay.p99", Gauge, "s", [], Development, "99th percentile of the event loop delay"),
    rt!("nodejs.eventloop.delay.mean", Gauge, "s", [], Development, "Mean event loop delay"),
    rt!("nodejs.eventloop.delay.max", Gauge, "s", [], Development, "Longest event loop delay"),
    rt!("nodejs.eventloop.utilization", Gauge, "1", [], Development, "Share of time the event loop was busy"),
    rt!("nodejs.active_handles", Gauge, "{handle}", [], Ket, "Open handles: sockets, servers, child processes"),
    rt!("nodejs.active_requests", Gauge, "{request}", [], Ket, "Requests to libuv in progress"),
    rt!(
        "cpython.gc.collections",
        Counter,
        "{collection}",
        ["generation"],
        Development,
        "Garbage collections by generation"
    ),
    rt!(
        "cpython.gc.collected_objects",
        Counter,
        "{object}",
        ["generation"],
        Development,
        "Objects collected by generation"
    ),
    rt!(
        "cpython.gc.uncollectable_objects",
        Counter,
        "{object}",
        ["generation"],
        Development,
        "Objects found but not collected, by generation"
    ),
    rt!("cpython.thread.count", Gauge, "{thread}", [], Ket, "Threads of the Python process"),
    rt!("cpython.thread.active", Gauge, "{thread}", [], Ket, "Python threads that were running when py-spy looked"),
    rt!("cpython.gil.holders", Gauge, "{thread}", [], Ket, "Python threads that held the GIL when py-spy looked"),
    rt!("go.goroutine.count", Gauge, "{goroutine}", [], Development, "Live goroutines"),
    rt!(
        "go.memory.used",
        Gauge,
        "By",
        ["go.memory.type"],
        Development,
        "Memory the Go runtime uses: stacks and everything else"
    ),
    rt!(
        "go.memory.heap",
        Gauge,
        "By",
        ["state"],
        Ket,
        "Go heap: allocated objects, spans in use, idle spans, and memory returned to the system"
    ),
    rt!("go.memory.allocated", Counter, "By", [], Development, "Memory allocated on the heap"),
    rt!("go.memory.allocations", Counter, "{allocation}", [], Development, "Heap allocations"),
    rt!("go.memory.gc.goal", Gauge, "By", [], Development, "Heap size that starts the next collection"),
    rt!("go.gc.count", Counter, "{gc_cycle}", [], Ket, "Completed garbage collection cycles"),
    rt!("go.gc.pause", Gauge, "s", ["quantile"], Ket, "Recent garbage collection pauses by quantile"),
    rt!("go.gc.pause.duration", Counter, "s", [], Ket, "Time the program was stopped by garbage collections"),
    rt!("go.processor.limit", Gauge, "{thread}", [], Development, "GOMAXPROCS"),
    rt!(
        "dotnet.process.cpu.utilization",
        Gauge,
        "1",
        [],
        Ket,
        "CPU use of the process, as a share of all logical CPUs"
    ),
    rt!("dotnet.process.memory.working_set", Gauge, "By", [], Stable, "Physical memory of the process"),
    rt!(
        "dotnet.gc.collections",
        Counter,
        "{collection}",
        ["dotnet.gc.heap.generation"],
        Stable,
        "Garbage collections by generation, counted since KRM attached"
    ),
    rt!("dotnet.gc.heap.size", Gauge, "By", [], Ket, "Size of the managed heap"),
    rt!(
        "dotnet.gc.heap.total_allocated",
        Counter,
        "By",
        [],
        Stable,
        "Memory allocated on the managed heap, counted since KRM attached"
    ),
    rt!(
        "dotnet.gc.last_collection.heap.size",
        Gauge,
        "By",
        ["dotnet.gc.heap.generation"],
        Stable,
        "Heap size by generation at the last collection"
    ),
    rt!(
        "dotnet.gc.last_collection.memory.committed_size",
        Gauge,
        "By",
        [],
        Stable,
        "Memory committed by the managed heap at the last collection"
    ),
    rt!(
        "dotnet.gc.heap.fragmentation",
        Gauge,
        "1",
        [],
        Ket,
        "Share of the managed heap that is free space between objects"
    ),
    rt!(
        "dotnet.gc.pause.utilization",
        Gauge,
        "1",
        [],
        Ket,
        "Share of time spent in garbage collections since the last one"
    ),
    rt!("dotnet.thread_pool.thread.count", Gauge, "{thread}", [], Stable, "Thread pool threads"),
    rt!("dotnet.thread_pool.queue.length", Gauge, "{work_item}", [], Stable, "Work items waiting for a thread"),
    rt!(
        "dotnet.thread_pool.work_item.count",
        Counter,
        "{work_item}",
        [],
        Stable,
        "Work items completed, counted since KRM attached"
    ),
    rt!(
        "dotnet.monitor.lock_contentions",
        Counter,
        "{contention}",
        [],
        Stable,
        "Contended monitor locks, counted since KRM attached"
    ),
    rt!("dotnet.exceptions", Counter, "{exception}", [], Stable, "Exceptions thrown, counted since KRM attached"),
    rt!("dotnet.timer.count", Gauge, "{timer}", [], Stable, "Active timers"),
    rt!("dotnet.assembly.count", Gauge, "{assembly}", [], Stable, "Assemblies loaded"),
    rt!(
        "beam.run_queue.length",
        Gauge,
        "{task}",
        ["scheduler"],
        Ket,
        "Processes and ports waiting to run, per scheduler"
    ),
    rt!("beam.scheduler.utilization", Gauge, "1", ["scheduler"], Ket, "Share of time a scheduler was busy"),
    rt!("beam.scheduler.count", Gauge, "{scheduler}", [], Ket, "Schedulers online"),
    rt!("beam.reductions", Counter, "{reduction}", [], Ket, "Reductions executed"),
    rt!("beam.memory.total", Gauge, "By", [], Ket, "Memory allocated by the emulator"),
    rt!("beam.memory", Gauge, "By", ["type"], Ket, "Memory by type: processes, binary, ets, atom, code"),
    rt!("beam.process.count", Gauge, "{process}", [], Ket, "Processes alive"),
    rt!("beam.process.limit", Gauge, "{process}", [], Ket, "Most processes the node allows"),
    rt!("beam.port.count", Gauge, "{port}", [], Ket, "Open ports"),
    rt!("beam.port.limit", Gauge, "{port}", [], Ket, "Most ports the node allows"),
    rt!("beam.atom.count", Gauge, "{atom}", [], Ket, "Atoms"),
    rt!("beam.atom.limit", Gauge, "{atom}", [], Ket, "Most atoms the node allows"),
    rt!("beam.ets.count", Gauge, "{table}", [], Ket, "ETS tables"),
    rt!("beam.ets.limit", Gauge, "{table}", [], Ket, "Most ETS tables the node allows"),
    rt!("beam.ets.table.memory", Gauge, "By", ["table"], Ket, "Memory of the largest ETS tables"),
    rt!("beam.gc.count", Counter, "{collection}", [], Ket, "Garbage collections"),
    rt!("beam.gc.reclaimed", Counter, "By", [], Ket, "Memory reclaimed by garbage collections"),
    rt!("beam.io", Counter, "By", ["direction"], Ket, "Bytes through ports (input, output)"),
    rt!("ruby.gc.count", Counter, "{run}", [], Ket, "Garbage collections"),
    rt!("ruby.gc.major.count", Counter, "{run}", [], Ket, "Major garbage collections"),
    rt!("ruby.gc.minor.count", Counter, "{run}", [], Ket, "Minor garbage collections"),
    rt!("ruby.heap.live_slots", Gauge, "{slot}", [], Ket, "Heap slots in use"),
    rt!("ruby.heap.free_slots", Gauge, "{slot}", [], Ket, "Free heap slots"),
    rt!("ruby.objects.allocated", Counter, "{object}", [], Ket, "Objects allocated"),
    rt!("ruby.thread.count", Gauge, "{thread}", [], Ket, "Threads of the Ruby process"),
    rt!(
        "ruby.thread.stack_depth",
        Gauge,
        "{frame}",
        [],
        Ket,
        "Frames of the Ruby stack rbspy saw (0: no Ruby code was running)"
    ),
    rt!("ruby.yjit.code_size", Gauge, "By", [], Ket, "Machine code generated by YJIT"),
    rt!("php.fpm.processes", Gauge, "{process}", ["pool", "state"], Ket, "PHP-FPM processes by state (active, idle)"),
    rt!(
        "php.fpm.processes.max_active",
        Gauge,
        "{process}",
        ["pool"],
        Ket,
        "Most processes active at once since the pool started"
    ),
    rt!("php.fpm.listen_queue", Gauge, "{connection}", ["pool"], Ket, "Connections waiting for a process"),
    rt!(
        "php.fpm.listen_queue.max",
        Gauge,
        "{connection}",
        ["pool"],
        Ket,
        "Most connections that waited at once since the pool started"
    ),
    rt!("php.fpm.listen_queue.limit", Gauge, "{connection}", ["pool"], Ket, "Size of the listen backlog"),
    rt!("php.fpm.accepted_connections", Counter, "{connection}", ["pool"], Ket, "Connections accepted"),
    rt!("php.fpm.max_children_reached", Counter, "{event}", ["pool"], Ket, "Times pm.max_children was reached"),
    rt!("php.fpm.slow_requests", Counter, "{request}", ["pool"], Ket, "Requests slower than request_slowlog_timeout"),
    rt!("php.fpm.uptime", Gauge, "s", ["pool"], Ket, "Time since the pool started"),
    rt!("php.fpm.memory.peak", Gauge, "By", ["pool"], Ket, "Highest memory use of a request"),
    rt!("php.opcache.hits", Counter, "{hit}", [], Ket, "OPcache lookups that found a compiled script"),
    rt!("php.opcache.misses", Counter, "{miss}", [], Ket, "OPcache lookups that did not"),
    rt!("php.opcache.hit_ratio", Gauge, "1", [], Ket, "Share of OPcache lookups that found a compiled script"),
    rt!("php.opcache.memory", Gauge, "By", ["state"], Ket, "OPcache memory (used, free, wasted)"),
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
