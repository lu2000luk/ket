//! macOS and Windows (and FreeBSD's disks and network) through `sysinfo`, plus a few native calls: Windows CPU
//! states and handle counts, BSD file counts through `sysctl`.

use std::sync::Mutex;

use sysinfo::{Components, Disks, Networks, System};

use super::CollectError;
use super::host::{CpuStat, DiskIo, Fds, FsUsage, Host, MemStat, Mount, NetIo, R, Temp, Uptime};

pub struct SysinfoHost {
    sys: Mutex<Option<System>>,
    disks: Mutex<Option<Disks>>,
    nets: Mutex<Option<Networks>>,
    comps: Mutex<Option<Components>>,
}

impl Default for SysinfoHost {
    fn default() -> Self {
        Self::new()
    }
}

fn err(e: sysinfo::Error) -> CollectError {
    match e {
        sysinfo::Error::Unsupported => CollectError::Unavailable("not supported on this OS".into()),
        other => CollectError::Failed(other.to_string()),
    }
}

/// Runs `f` on a lazily created sysinfo value (created and listed on first use).
fn with<T, U>(
    slot: &Mutex<Option<T>>,
    init: impl FnOnce() -> Result<T, sysinfo::Error>,
    f: impl FnOnce(&mut T, bool) -> U,
) -> R<U> {
    let mut g = slot.lock().unwrap_or_else(|p| p.into_inner());
    let fresh = g.is_none();
    if fresh {
        *g = Some(init().map_err(err)?);
    }
    Ok(f(g.as_mut().expect("initialized"), fresh))
}

impl SysinfoHost {
    pub fn new() -> Self {
        Self { sys: Mutex::new(None), disks: Mutex::new(None), nets: Mutex::new(None), comps: Mutex::new(None) }
    }
}

impl Host for SysinfoHost {
    fn cpu(&self) -> R<CpuStat> {
        let (usage, core_usage, count) = with(&self.sys, System::new, |s, fresh| {
            s.refresh_cpu_usage();
            let cores: Vec<f64> = s.cpus().iter().map(|c| f64::from(c.usage()) / 100.0).collect();
            // the first refresh has no previous sample, so its usage is meaningless
            let usage = (!fresh).then(|| f64::from(s.global_cpu_usage()) / 100.0);
            (usage, if fresh { Vec::new() } else { cores }, s.cpus().len() as u64)
        })?;
        let load = if cfg!(windows) { None } else { System::load_average().ok().map(|l| [l.one, l.five, l.fifteen]) };
        Ok(CpuStat {
            times: native::cpu_times(),
            usage,
            core_usage,
            logical_count: Some(count),
            load,
            ..Default::default()
        })
    }

    fn memory(&self) -> R<MemStat> {
        let mut m = with(&self.sys, System::new, |s, _| {
            s.refresh_memory();
            MemStat {
                total: s.total_memory(),
                free: s.free_memory(),
                available: Some(s.available_memory()),
                swap_total: Some(s.total_swap()),
                swap_free: Some(s.free_swap()),
                ..Default::default()
            }
        })?;
        m.cached = native::cached_bytes();
        Ok(m)
    }

    fn mounts(&self) -> R<Vec<Mount>> {
        with(&self.disks, Disks::new_with_refreshed_list, |d, fresh| {
            if !fresh {
                d.refresh(true);
            }
            d.iter()
                .map(|x| Mount {
                    device: x.name().to_string_lossy().into_owned(),
                    mountpoint: x.mount_point().to_string_lossy().into_owned(),
                    fstype: x.file_system().to_string_lossy().into_owned(),
                })
                .collect()
        })
    }

    fn fs_usage(&self, mount: &Mount) -> R<FsUsage> {
        with(&self.disks, Disks::new_with_refreshed_list, |d, _| {
            d.iter().find(|x| x.mount_point().to_string_lossy() == mount.mountpoint).map(|x| {
                let (inodes_total, inodes_free) = native::inodes(x.mount_point());
                FsUsage {
                    total: x.total_space(),
                    free: x.available_space(),
                    avail: x.available_space(),
                    inodes_total,
                    inodes_free,
                }
            })
        })?
        .ok_or_else(|| CollectError::Failed(format!("{} vanished", mount.mountpoint)))
    }

    fn disk_io(&self) -> R<Vec<DiskIo>> {
        with(&self.disks, Disks::new_with_refreshed_list, |d, fresh| {
            if !fresh {
                d.refresh(true);
            }
            let mut seen = std::collections::HashSet::new();
            d.iter()
                .filter(|x| seen.insert(x.name().to_owned()))
                .map(|x| {
                    let u = x.usage();
                    DiskIo {
                        device: x.name().to_string_lossy().into_owned(),
                        read_bytes: u.total_read_bytes,
                        write_bytes: u.total_written_bytes,
                        ..Default::default()
                    }
                })
                .collect()
        })
    }

    fn net_io(&self) -> R<Vec<NetIo>> {
        with(&self.nets, Networks::new_with_refreshed_list, |n, fresh| {
            if !fresh {
                n.refresh(true);
            }
            n.iter()
                .map(|(name, x)| NetIo {
                    interface: name.to_string_lossy().into_owned(),
                    rx_bytes: x.total_received(),
                    tx_bytes: x.total_transmitted(),
                    rx_packets: x.total_packets_received(),
                    tx_packets: x.total_packets_transmitted(),
                    rx_errors: x.total_errors_on_received(),
                    tx_errors: x.total_errors_on_transmitted(),
                    rx_dropped: None,
                    tx_dropped: None,
                })
                .collect()
        })
    }

    fn uptime(&self) -> R<Uptime> {
        let seconds = System::uptime().map_err(err)? as f64;
        Ok(Uptime { seconds, boot_time: System::boot_time().ok() })
    }

    fn temperatures(&self) -> R<Vec<Temp>> {
        let out = with(&self.comps, Components::new_with_refreshed_list, |c, fresh| {
            if !fresh {
                c.refresh(true);
            }
            c.iter()
                .filter_map(|x| {
                    let t = f64::from(x.temperature()?);
                    t.is_finite().then(|| Temp { sensor: x.label().to_string(), celsius: t })
                })
                .collect::<Vec<_>>()
        })?;
        if out.is_empty() {
            return Err(CollectError::Unavailable(
                "no readable sensors (Windows needs vendor WMI drivers; macOS needs root for SMC)".into(),
            ));
        }
        Ok(out)
    }

    fn fds(&self) -> R<Fds> {
        native::fds()
    }
}

#[cfg(windows)]
mod native {
    use super::super::host::{CpuTimes, Fds, R};
    use super::CollectError;
    use windows::Win32::Foundation::FILETIME;
    use windows::Win32::System::ProcessStatus::{GetPerformanceInfo, PERFORMANCE_INFORMATION};
    use windows::Win32::System::Threading::GetSystemTimes;

    fn ft(f: FILETIME) -> f64 {
        ((u64::from(f.dwHighDateTime) << 32) | u64::from(f.dwLowDateTime)) as f64
    }

    /// Total user/system/idle times (kernel time includes idle).
    pub fn cpu_times() -> Option<CpuTimes> {
        let (mut idle, mut kernel, mut user) = (FILETIME::default(), FILETIME::default(), FILETIME::default());
        // SAFETY: three valid out-pointers to FILETIME structs on the stack.
        unsafe { GetSystemTimes(Some(&mut idle), Some(&mut kernel), Some(&mut user)) }.ok()?;
        let (i, k, u) = (ft(idle), ft(kernel), ft(user));
        Some(CpuTimes { user: u, system: (k - i).max(0.0), idle: i, ..Default::default() })
    }

    fn perf() -> Option<PERFORMANCE_INFORMATION> {
        let mut p = PERFORMANCE_INFORMATION { cb: size_of::<PERFORMANCE_INFORMATION>() as u32, ..Default::default() };
        // SAFETY: `p` is a valid, correctly sized PERFORMANCE_INFORMATION with `cb` set.
        unsafe { GetPerformanceInfo(&mut p, p.cb) }.ok()?;
        Some(p)
    }

    pub fn cached_bytes() -> Option<u64> {
        perf().map(|p| p.SystemCache as u64 * p.PageSize as u64)
    }

    pub fn fds() -> R<Fds> {
        perf()
            .map(|p| Fds { open: u64::from(p.HandleCount), max: None })
            .ok_or_else(|| CollectError::Failed("GetPerformanceInfo failed".into()))
    }

    pub fn inodes(_: &std::path::Path) -> (Option<u64>, Option<u64>) {
        (None, None)
    }
}

#[cfg(not(windows))]
mod native {
    use super::super::host::{CpuTimes, Fds, R};
    use super::CollectError;
    use crate::collect::freebsd::SysctlDump;

    pub fn cpu_times() -> Option<CpuTimes> {
        None
    }

    pub fn cached_bytes() -> Option<u64> {
        None
    }

    /// macOS `kern.num_files`/`kern.maxfiles`, FreeBSD `kern.openfiles`/`kern.maxfiles`.
    pub fn fds() -> R<Fds> {
        let out = std::process::Command::new("sysctl")
            .args(["kern.num_files", "kern.openfiles", "kern.maxfiles"])
            .output()?;
        let d = SysctlDump::parse(&String::from_utf8_lossy(&out.stdout));
        let open = d
            .u64("kern.num_files")
            .or_else(|| d.u64("kern.openfiles"))
            .ok_or_else(|| CollectError::Unavailable("no open-file sysctl".into()))?;
        Ok(Fds { open, max: d.u64("kern.maxfiles") })
    }

    #[cfg(unix)]
    #[allow(clippy::unnecessary_cast)] // statvfs field widths differ by OS
    pub fn inodes(p: &std::path::Path) -> (Option<u64>, Option<u64>) {
        use std::os::unix::ffi::OsStrExt;
        let Ok(c) = std::ffi::CString::new(p.as_os_str().as_bytes()) else { return (None, None) };
        let mut s = std::mem::MaybeUninit::<libc::statvfs>::uninit();
        // SAFETY: valid NUL-terminated path and a properly sized out-parameter.
        if unsafe { libc::statvfs(c.as_ptr(), s.as_mut_ptr()) } != 0 {
            return (None, None);
        }
        // SAFETY: statvfs returned 0, so it filled `s`.
        let s = unsafe { s.assume_init() };
        (Some(s.f_files as u64), Some(s.f_ffree as u64))
    }

    #[cfg(not(unix))]
    pub fn inodes(_: &std::path::Path) -> (Option<u64>, Option<u64>) {
        (None, None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // the real machine running the tests: every source answers or says why not, nothing panics
    #[test]
    fn live_host_smoke() {
        let h = SysinfoHost::new();
        let m = h.memory().unwrap();
        assert!(m.total > 0 && m.free <= m.total);
        let c1 = h.cpu().unwrap();
        assert!(c1.logical_count.unwrap() > 0);
        assert!(h.uptime().unwrap().seconds > 0.0);
        for r in [
            h.mounts().map(|_| ()),
            h.net_io().map(|_| ()),
            h.disk_io().map(|_| ()),
            h.temperatures().map(|_| ()),
            h.fds().map(|_| ()),
        ] {
            if let Err(e) = r {
                assert!(!matches!(e, CollectError::Failed(_)) || cfg!(not(windows)), "{e}");
            }
        }
        if cfg!(windows) {
            assert!(c1.times.is_some(), "GetSystemTimes");
            assert!(h.fds().unwrap().open > 0, "handle count");
        }
    }
}
