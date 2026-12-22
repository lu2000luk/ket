//! Platform-neutral host readings and the [`Host`] trait the host collectors read through. Linux reads `/proc` and
//! `/sys` under `host_root` ([`super::linux`]), FreeBSD reads sysctls ([`super::freebsd`]), macOS and Windows go through
//! `sysinfo` ([`super::sys`]); tests use [`RecordedHost`] with recorded readings.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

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

pub type R<T> = Result<T, CollectError>;

/// Where host readings come from. Implementations are cheap to call repeatedly and safe to share.
pub trait Host: Send + Sync {
    fn cpu(&self) -> R<CpuStat>;
    fn memory(&self) -> R<MemStat>;
    fn mounts(&self) -> R<Vec<Mount>>;
    fn fs_usage(&self, mount: &Mount) -> R<FsUsage>;
    fn disk_io(&self) -> R<Vec<DiskIo>>;
    fn net_io(&self) -> R<Vec<NetIo>>;
    fn uptime(&self) -> R<Uptime>;
    fn temperatures(&self) -> R<Vec<Temp>>;
    fn fds(&self) -> R<Fds>;
    /// Where the measured machine's files are (`host_root`).
    fn root(&self) -> PathBuf {
        "/".into()
    }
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
}
