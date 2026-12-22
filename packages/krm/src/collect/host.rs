//! Platform-neutral host readings and the [`Host`] trait the host collectors read through. Linux reads `/proc` and
//! `/sys` under `host_root` ([`super::linux`]), FreeBSD reads sysctls ([`super::freebsd`]), macOS and Windows go through
//! `sysinfo` ([`super::sys`]); tests use [`RecordedHost`] with recorded readings.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use super::CollectError;

/// Cumulative CPU time per state (any unit: only ratios of deltas are used).
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct CpuTimes {
    pub user: f64,
    pub nice: f64,
    pub system: f64,
    pub idle: f64,
    pub iowait: f64,
    pub irq: f64,
    pub softirq: f64,
    pub steal: f64,
}

impl CpuTimes {
    pub fn total(&self) -> f64 {
        self.user + self.nice + self.system + self.idle + self.iowait + self.irq + self.softirq + self.steal
    }

    /// `(state, share)` of the time between `prev` and `self`; `None` when no time passed or a counter went back.
    pub fn shares_since(&self, prev: &CpuTimes) -> Option<Vec<(&'static str, f64)>> {
        let d = |a: f64, b: f64| a - b;
        let parts = [
            ("user", d(self.user + self.nice, prev.user + prev.nice)),
            ("system", d(self.system + self.irq + self.softirq, prev.system + prev.irq + prev.softirq)),
            ("iowait", d(self.iowait, prev.iowait)),
            ("steal", d(self.steal, prev.steal)),
            ("idle", d(self.idle, prev.idle)),
        ];
        let total: f64 = parts.iter().map(|p| p.1).sum();
        if total <= 0.0 || parts.iter().any(|p| p.1 < 0.0) {
            return None;
        }
        Some(parts.iter().map(|(s, v)| (*s, v / total)).collect())
    }
}

/// Linux pressure stall information for one resource: `(avg10, avg60, avg300)` percentages.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Psi {
    pub some: [f64; 3],
    pub full: Option<[f64; 3]>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct CpuStat {
    /// Cumulative times (Linux, FreeBSD, Windows total).
    pub times: Option<CpuTimes>,
    pub core_times: Vec<CpuTimes>,
    /// Busy share 0..1 where the OS gives only usage (sysinfo).
    pub usage: Option<f64>,
    pub core_usage: Vec<f64>,
    pub logical_count: Option<u64>,
    pub load: Option<[f64; 3]>,
    pub context_switches: Option<u64>,
    pub interrupts: Option<u64>,
    pub pressure: Option<Psi>,
    /// cgroup CPU quota in cores.
    pub cgroup_limit: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct MemStat {
    pub total: u64,
    pub free: u64,
    pub available: Option<u64>,
    pub buffers: Option<u64>,
    pub cached: Option<u64>,
    pub swap_total: Option<u64>,
    pub swap_free: Option<u64>,
    pub faults_minor: Option<u64>,
    pub faults_major: Option<u64>,
    pub pressure: Option<Psi>,
    pub cgroup_limit: Option<u64>,
    pub cgroup_usage: Option<u64>,
}

impl MemStat {
    /// Used = total − free − buffers − cached (as `free(1)`).
    pub fn used(&self) -> u64 {
        self.total
            .saturating_sub(self.free)
            .saturating_sub(self.buffers.unwrap_or(0))
            .saturating_sub(self.cached.unwrap_or(0))
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Mount {
    pub device: String,
    pub mountpoint: String,
    pub fstype: String,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct FsUsage {
    pub total: u64,
    /// Free including the root-reserved blocks.
    pub free: u64,
    /// Free for unprivileged users.
    pub avail: u64,
    pub inodes_total: Option<u64>,
    pub inodes_free: Option<u64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct DiskIo {
    pub device: String,
    pub read_bytes: u64,
    pub write_bytes: u64,
    pub read_ops: Option<u64>,
    pub write_ops: Option<u64>,
    pub io_time_ms: Option<u64>,
    pub in_flight: Option<u64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct NetIo {
    pub interface: String,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub rx_packets: u64,
    pub tx_packets: u64,
    pub rx_errors: u64,
    pub tx_errors: u64,
    pub rx_dropped: Option<u64>,
    pub tx_dropped: Option<u64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Uptime {
    pub seconds: f64,
    pub boot_time: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Temp {
    pub sensor: String,
    pub celsius: f64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Fds {
    pub open: u64,
    pub max: Option<u64>,
}

/// One process. `cpu_s` is cumulative; [`Host::process_detail`] fills what costs a read (or a grant) per process.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Proc {
    pub pid: u32,
    /// Tells a reused pid from the process that had it before (any unit).
    pub start: u64,
    pub name: String,
    pub exe: Option<String>,
    pub cmdline: Vec<String>,
    pub user: Option<String>,
    /// `running`, `sleeping`, `blocked`, `idle`, `stopped` or `zombie`.
    pub state: String,
    pub cpu_s: f64,
    pub rss: u64,
    pub virt: u64,
    pub uptime_s: f64,
    pub threads: Option<u64>,
    /// `/proc/<pid>/cgroup` (Linux).
    pub cgroup: Option<String>,
    // detail
    pub fds: Option<u64>,
    pub read_bytes: Option<u64>,
    pub write_bytes: Option<u64>,
}

/// Which costlier fields [`Host::processes`] reads for every process.
#[derive(Debug, Clone, Copy, Default)]
pub struct ProcWant {
    /// Executable path and command line.
    pub cmdline: bool,
    pub cgroup: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ProcTable {
    /// A steady clock in seconds, read with the table (CPU shares divide by its deltas).
    pub at_s: f64,
    /// Logical CPUs.
    pub cpus: u64,
    pub procs: Vec<Proc>,
}

/// TCP connection states in their OTel names (`network.connection.state`).
pub const TCP_STATES: &[&str] = &[
    "established",
    "syn_sent",
    "syn_received",
    "fin_wait_1",
    "fin_wait_2",
    "time_wait",
    "closed",
    "close_wait",
    "last_ack",
    "listen",
    "closing",
];

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct TcpTable {
    /// Local port and index into [`TCP_STATES`] of every connection.
    pub conns: Vec<(u16, u8)>,
    pub retransmits: Option<u64>,
    /// Connections dropped because a listen backlog was full or its socket had no room.
    pub listen_drops: Option<u64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Battery {
    pub name: String,
    /// 0..1
    pub charge: Option<f64>,
    /// `charging`, `discharging`, `full`, `not_charging` or `unknown`.
    pub state: String,
    /// Full charge over design capacity.
    pub health: Option<f64>,
    pub cycles: Option<u64>,
    /// Seconds until empty (discharging) or full (charging).
    pub time_left_s: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Gpu {
    pub id: String,
    pub name: String,
    /// 0..1
    pub utilization: Option<f64>,
    pub mem_used: Option<u64>,
    pub mem_total: Option<u64>,
    pub celsius: Option<f64>,
    pub power_w: Option<f64>,
    pub power_limit_w: Option<f64>,
    /// 0..1
    pub fan: Option<f64>,
    pub core_hz: Option<f64>,
    pub memory_hz: Option<f64>,
    /// `(pid, process name, bytes of GPU memory)`
    pub processes: Vec<(u32, String, u64)>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct WinService {
    pub name: String,
    /// `running`, `stopped`, `start_pending`, `stop_pending`, `continue_pending`, `pause_pending` or `paused`.
    pub state: String,
    /// Starts with Windows (automatic, and not only on a trigger).
    pub auto_start: bool,
}

pub type R<T> = Result<T, CollectError>;

fn unavailable<T>() -> R<T> {
    Err(CollectError::Unavailable("not available on this system".into()))
}

/// How long the short tools of the OS (`netstat`, `ioreg`, `ps`, `sysctl`) may take: under every collector's default
/// deadline.
pub const TOOL_TIMEOUT: Duration = Duration::from_secs(5);

/// Runs a command for at most `timeout` and returns its stdout. A missing program or a non-zero exit is `Unavailable` with the reason:
/// these tools (systemctl, netstat, ioreg) fail when what they show does not exist here.
pub fn run_command(argv: &[&str], timeout: Duration) -> R<String> {
    let until = Instant::now() + timeout;
    let failed = |e: std::io::Error| match e.kind() {
        std::io::ErrorKind::NotFound => CollectError::Unavailable(format!("{} is not installed", argv[0])),
        _ => CollectError::Failed(format!("{}: {e}", argv[0])),
    };
    let mut cmd = Command::new(argv[0]);
    cmd.args(&argv[1..]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(failed)?;
    let (out, err) = (read_all(child.stdout.take()), read_all(child.stderr.take()));
    let left = || until.saturating_duration_since(Instant::now());
    let status = loop {
        match child.try_wait().map_err(failed)? {
            Some(status) => break Some(status),
            None if left().is_zero() => break None,
            None => thread::sleep(Duration::from_millis(10).min(left())),
        }
    };
    // a process it left behind can hold the pipes open after it ended
    let text = |rx: mpsc::Receiver<Vec<u8>>| rx.recv_timeout(left().max(Duration::from_millis(100))).ok();
    let Some((status, out, err)) = status.and_then(|s| Some((s, text(out)?, text(err)?))) else {
        let _ = child.kill();
        // reaped on its own thread: a process stuck in the kernel does not even end when it is killed
        thread::spawn(move || child.wait());
        return Err(CollectError::Failed(format!(
            "`{}` did not end within {} s and was stopped: run it by hand to see what it waits for",
            argv.join(" "),
            timeout.as_secs_f64()
        )));
    };
    if status.success() {
        return Ok(String::from_utf8_lossy(&out).into_owned());
    }
    let err = String::from_utf8_lossy(&err);
    let first: String = err.trim().lines().next().unwrap_or("").chars().take(300).collect();
    Err(CollectError::Unavailable(format!("{} exited with {status}: {first}", argv[0])))
}

fn read_all(pipe: Option<impl Read + Send + 'static>) -> mpsc::Receiver<Vec<u8>> {
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        let mut buf = Vec::new();
        if let Some(mut p) = pipe {
            let _ = p.read_to_end(&mut buf);
        }
        let _ = tx.send(buf);
    });
    rx
}

/// Where host readings come from. Implementations are cheap to call repeatedly and safe to share. Sources that exist
/// on some systems only default to `Unavailable`.
pub trait Host: Send + Sync {
    /// Prefix of the measured machine's files (Linux: `/` or `host_root`); `None` where KRM does not read files.
    fn root(&self) -> Option<&Path> {
        None
    }
    fn processes(&self, _want: ProcWant) -> R<ProcTable> {
        unavailable()
    }
    /// Fills `exe`, `cmdline`, `fds` and the IO bytes; what may not be read stays empty and is the error.
    fn process_detail(&self, _p: &mut Proc) -> R<()> {
        Ok(())
    }
    fn tcp(&self) -> R<TcpTable> {
        unavailable()
    }
    fn batteries(&self) -> R<Vec<Battery>> {
        unavailable()
    }
    /// The GPUs KRM can read, and why it cannot read others.
    fn gpus(&self) -> (Vec<Gpu>, Option<CollectError>) {
        (Vec::new(), Some(CollectError::Unavailable("no GPU reader for this system".into())))
    }
    fn windows_services(&self) -> R<Vec<WinService>> {
        unavailable()
    }
    /// `systemctl` and its like, run on the measured machine for at most `timeout`.
    fn command(&self, _argv: &[&str], _timeout: Duration) -> R<String> {
        unavailable()
    }
    /// A small text file of the measured machine (a pidfile).
    fn read_file(&self, path: &str) -> R<String> {
        let path = match self.root() {
            Some(root) => root.join(path.trim_start_matches('/')),
            None => path.into(),
        };
        Ok(std::fs::read_to_string(path)?)
    }

    fn cpu(&self) -> R<CpuStat>;
    fn memory(&self) -> R<MemStat>;
    fn mounts(&self) -> R<Vec<Mount>>;
    fn fs_usage(&self, mount: &Mount) -> R<FsUsage>;
    fn disk_io(&self) -> R<Vec<DiskIo>>;
    fn net_io(&self) -> R<Vec<NetIo>>;
    fn uptime(&self) -> R<Uptime>;
    fn temperatures(&self) -> R<Vec<Temp>>;
    fn fds(&self) -> R<Fds>;
}

/// The host of this machine (`host_root` applies on Linux; other OSes read the running system).
pub fn detect(host_root: Option<&Path>) -> Arc<dyn Host> {
    #[cfg(target_os = "linux")]
    {
        Arc::new(super::linux::LinuxHost::system(host_root.unwrap_or(Path::new("/"))))
    }
    #[cfg(target_os = "freebsd")]
    {
        let _ = host_root;
        Arc::new(super::freebsd::FreeBsdHost::system())
    }
    #[cfg(not(any(target_os = "linux", target_os = "freebsd")))]
    {
        let _ = host_root;
        Arc::new(super::sys::SysinfoHost::new())
    }
}

/// One recorded reading of every host source.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Snapshot {
    pub cpu: Option<CpuStat>,
    pub memory: Option<MemStat>,
    pub mounts: Option<Vec<(Mount, FsUsage)>>,
    pub disk_io: Option<Vec<DiskIo>>,
    pub net_io: Option<Vec<NetIo>>,
    pub uptime: Option<Uptime>,
    pub temperatures: Option<Vec<Temp>>,
    pub fds: Option<Fds>,
    pub processes: Option<ProcTable>,
    pub tcp: Option<TcpTable>,
    pub batteries: Option<Vec<Battery>>,
    pub gpus: Option<Vec<Gpu>>,
    pub windows_services: Option<Vec<WinService>>,
    /// Command output by the first words of the command line.
    pub commands: Option<BTreeMap<String, String>>,
}

/// Recorded readings (macOS and Windows fixtures, 26 §20): each [`RecordedHost::advance`] moves to the next
/// snapshot; a missing source is `unavailable`.
#[derive(Debug, Default)]
pub struct RecordedHost {
    snaps: Vec<Snapshot>,
    at: AtomicUsize,
}

impl RecordedHost {
    pub fn new(snaps: Vec<Snapshot>) -> Self {
        Self { snaps, at: AtomicUsize::new(0) }
    }

    pub fn from_json(src: &str) -> Result<Self, String> {
        serde_json::from_str(src).map(Self::new).map_err(|e| e.to_string())
    }

    pub fn advance(&self) {
        self.at.fetch_add(1, Ordering::SeqCst);
    }

    fn snap(&self) -> &Snapshot {
        let i = self.at.load(Ordering::SeqCst).min(self.snaps.len().saturating_sub(1));
        &self.snaps[i]
    }

    fn get<T: Clone>(&self, f: impl Fn(&Snapshot) -> &Option<T>, what: &str) -> R<T> {
        f(self.snap()).clone().ok_or_else(|| CollectError::Unavailable(format!("no {what} in recording")))
    }
}

impl Host for RecordedHost {
    fn cpu(&self) -> R<CpuStat> {
        self.get(|s| &s.cpu, "cpu")
    }
    fn memory(&self) -> R<MemStat> {
        self.get(|s| &s.memory, "memory")
    }
    fn mounts(&self) -> R<Vec<Mount>> {
        self.get(|s| &s.mounts, "mounts").map(|v| v.into_iter().map(|(m, _)| m).collect())
    }
    fn fs_usage(&self, mount: &Mount) -> R<FsUsage> {
        self.get(|s| &s.mounts, "mounts")?
            .into_iter()
            .find(|(m, _)| m == mount)
            .map(|(_, u)| u)
            .ok_or_else(|| CollectError::Failed(format!("{} vanished", mount.mountpoint)))
    }
    fn disk_io(&self) -> R<Vec<DiskIo>> {
        self.get(|s| &s.disk_io, "disk io")
    }
    fn net_io(&self) -> R<Vec<NetIo>> {
        self.get(|s| &s.net_io, "network")
    }
    fn uptime(&self) -> R<Uptime> {
        self.get(|s| &s.uptime, "uptime")
    }
    fn temperatures(&self) -> R<Vec<Temp>> {
        self.get(|s| &s.temperatures, "temperatures")
    }
    fn fds(&self) -> R<Fds> {
        self.get(|s| &s.fds, "fds")
    }
    fn processes(&self, _: ProcWant) -> R<ProcTable> {
        self.get(|s| &s.processes, "processes")
    }
    fn tcp(&self) -> R<TcpTable> {
        self.get(|s| &s.tcp, "tcp")
    }
    fn batteries(&self) -> R<Vec<Battery>> {
        self.get(|s| &s.batteries, "batteries")
    }
    fn gpus(&self) -> (Vec<Gpu>, Option<CollectError>) {
        match self.get(|s| &s.gpus, "gpus") {
            Ok(v) => (v, None),
            Err(e) => (Vec::new(), Some(e)),
        }
    }
    fn windows_services(&self) -> R<Vec<WinService>> {
        self.get(|s| &s.windows_services, "windows services")
    }
    fn command(&self, argv: &[&str], _: Duration) -> R<String> {
        recorded_command(&self.get(|s| &s.commands, "commands")?, argv)
    }
}

/// The output recorded for the longest key `argv` starts with.
pub fn recorded_command(all: &BTreeMap<String, String>, argv: &[&str]) -> R<String> {
    let line = argv.join(" ");
    all.iter()
        .filter(|(k, _)| line.starts_with(k.as_str()))
        .max_by_key(|(k, _)| k.len())
        .map(|(_, v)| v.clone())
        .ok_or_else(|| CollectError::Unavailable(format!("{} is not recorded", argv[0])))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands_end_at_their_timeout() {
        let shell = |line: &'static str| if cfg!(windows) { ["cmd", "/c", line] } else { ["sh", "-c", line] };
        assert_eq!(run_command(&shell("echo hi"), Duration::from_secs(30)).unwrap().trim(), "hi");
        assert!(matches!(run_command(&shell("exit 3"), Duration::from_secs(30)), Err(CollectError::Unavailable(_))));
        assert!(matches!(run_command(&["krm-no-such-tool"], TOOL_TIMEOUT), Err(CollectError::Unavailable(_))));
        let hang: &[&str] = if cfg!(windows) { &["ping", "-n", "60", "127.0.0.1"] } else { &["sleep", "60"] };
        let started = Instant::now();
        let r = run_command(hang, Duration::from_millis(200));
        assert!(matches!(&r, Err(CollectError::Failed(m)) if m.contains(hang[0])), "{r:?}");
        assert!(started.elapsed() < Duration::from_secs(30));
    }
}
