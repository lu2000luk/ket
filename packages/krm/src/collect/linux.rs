//! Linux: `/proc`, `/sys` and cgroup files read under `host_root` (`/host` in container installs), so the same code
//! runs against recorded trees in `tests/fixtures/linux/<case>/`. The parsers are plain functions and compile on
//! every OS; only `statvfs` needs Linux.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use super::CollectError;
use super::host::{
    Battery, CpuStat, CpuTimes, DiskIo, Fds, FsUsage, Gpu, Host, MemStat, Mount, NetIo, Proc, ProcTable, ProcWant, Psi,
    R, TcpTable, Temp, Uptime, run_command,
};
use super::{gpu, power, procfs};

type StatFs = Box<dyn Fn(&Path) -> R<FsUsage> + Send + Sync>;

type Command = Box<dyn Fn(&[&str], Duration) -> R<String> + Send + Sync>;

pub struct LinuxHost {
    root: PathBuf,
    statfs: StatFs,
    command: Command,
}

impl LinuxHost {
    /// Reads the files under `root`; `statfs` measures a mount (given as the path under `root`).
    pub fn new(root: impl Into<PathBuf>, statfs: StatFs) -> Self {
        Self {
            root: root.into(),
            statfs,
            command: Box::new(|_, _| Err(CollectError::Unavailable("not recorded".into()))),
        }
    }

    /// Replaces how commands run (`systemctl`).
    pub fn with_command(mut self, command: Command) -> Self {
        self.command = command;
        self
    }

    /// The running system (or `host_root`), with `statvfs(2)`.
    pub fn system(root: &Path) -> Self {
        let host = Self::new(root, Box::new(statvfs));
        if root == Path::new("/") {
            return host.with_command(Box::new(run_command));
        }
        host.with_command(Box::new(|argv, _| {
            Err(CollectError::Unavailable(format!(
                "{} runs on the host, not in KRM's container: install KRM as a service (`krm service install`)",
                argv[0]
            )))
        }))
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }

    fn read(&self, rel: &str) -> R<String> {
        Ok(fs::read_to_string(self.path(rel))?)
    }

    fn read_opt(&self, rel: &str) -> Option<String> {
        fs::read_to_string(self.path(rel)).ok()
    }
}

#[cfg(unix)]
#[allow(clippy::unnecessary_cast)] // statvfs field widths differ by OS (u32 on macOS, u64 on Linux)
fn statvfs(path: &Path) -> R<FsUsage> {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    let c = CString::new(path.as_os_str().as_bytes()).map_err(|e| CollectError::Failed(e.to_string()))?;
    let mut s = std::mem::MaybeUninit::<libc::statvfs>::uninit();
    // SAFETY: `c` is a valid NUL-terminated path and `s` is a properly sized out-parameter.
    let rc = unsafe { libc::statvfs(c.as_ptr(), s.as_mut_ptr()) };
    if rc != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    // SAFETY: statvfs returned 0, so it filled `s`.
    let s = unsafe { s.assume_init() };
    let frsize = s.f_frsize as u64;
    Ok(FsUsage {
        total: s.f_blocks as u64 * frsize,
        free: s.f_bfree as u64 * frsize,
        avail: s.f_bavail as u64 * frsize,
        inodes_total: Some(s.f_files as u64),
        inodes_free: Some(s.f_ffree as u64),
    })
}

#[cfg(not(unix))]
fn statvfs(_: &Path) -> R<FsUsage> {
    Err(CollectError::Unavailable("statvfs needs a Unix host".into()))
}

pub(super) fn num<T: std::str::FromStr>(s: &str) -> Option<T> {
    s.trim().parse().ok()
}

/// Parsed `/proc/stat`: totals, per-core times, `ctxt`, `intr`, `btime`.
pub type ProcStat = (Option<CpuTimes>, Vec<CpuTimes>, Option<u64>, Option<u64>, Option<u64>);

/// `/proc/stat`.
pub fn parse_stat(src: &str) -> ProcStat {
    let (mut total, mut cores, mut ctxt, mut intr, mut btime) = (None, Vec::new(), None, None, None);
    for line in src.lines() {
        let mut f = line.split_whitespace();
        let Some(key) = f.next() else { continue };
        let vals: Vec<f64> = f.map(|v| v.parse().unwrap_or(0.0)).collect();
        let at = |i: usize| vals.get(i).copied().unwrap_or(0.0);
        if key.starts_with("cpu") {
            let t = CpuTimes {
                user: at(0),
                nice: at(1),
                system: at(2),
                idle: at(3),
                iowait: at(4),
                irq: at(5),
                softirq: at(6),
                steal: at(7),
            };
            if key == "cpu" { total = Some(t) } else { cores.push(t) }
        } else {
            match key {
                "ctxt" => ctxt = vals.first().map(|v| *v as u64),
                "intr" => intr = vals.first().map(|v| *v as u64),
                "btime" => btime = vals.first().map(|v| *v as u64),
                _ => {}
            }
        }
    }
    (total, cores, ctxt, intr, btime)
}

/// `/proc/loadavg`.
pub fn parse_loadavg(src: &str) -> Option<[f64; 3]> {
    let v: Vec<f64> = src.split_whitespace().take(3).filter_map(num).collect();
    (v.len() == 3).then(|| [v[0], v[1], v[2]])
}

/// `/proc/pressure/<resource>`.
pub fn parse_psi(src: &str) -> Option<Psi> {
    let line = |kind: &str| -> Option<[f64; 3]> {
        let l = src.lines().find(|l| l.starts_with(kind))?;
        let get = |k: &str| l.split_whitespace().find_map(|p| p.strip_prefix(k)).and_then(num::<f64>);
        Some([get("avg10=")?, get("avg60=")?, get("avg300=")?])
    };
    Some(Psi { some: line("some")?, full: line("full") })
}

/// `/proc/meminfo` and `/proc/vmstat` (page faults).
pub fn parse_meminfo(src: &str, vmstat: Option<&str>) -> Option<MemStat> {
    let kb = |key: &str| -> Option<u64> {
        src.lines()
            .find_map(|l| l.strip_prefix(key).and_then(|r| r.strip_prefix(':')))
            .and_then(|r| num::<u64>(r.trim().trim_end_matches("kB")))
            .map(|v| v * 1024)
    };
    let vm = |key: &str| -> Option<u64> {
        vmstat?.lines().find_map(|l| l.strip_prefix(key).and_then(|r| r.strip_prefix(' '))).and_then(num)
    };
    let pgfault = vm("pgfault");
    let major = vm("pgmajfault");
    Some(MemStat {
        total: kb("MemTotal")?,
        free: kb("MemFree")?,
        available: kb("MemAvailable"),
        buffers: kb("Buffers"),
        cached: kb("Cached").map(|c| c + kb("SReclaimable").unwrap_or(0)),
        swap_total: kb("SwapTotal"),
        swap_free: kb("SwapFree"),
        faults_minor: pgfault.map(|all| all.saturating_sub(major.unwrap_or(0))),
        faults_major: major,
        pressure: None,
        cgroup_limit: None,
        cgroup_usage: None,
    })
}

/// `/proc/<pid>/mounts` (octal escapes such as `\040` decoded).
pub fn parse_mounts(src: &str) -> Vec<Mount> {
    let unescape = |s: &str| -> String {
        let b = s.as_bytes();
        let mut out = Vec::with_capacity(b.len());
        let mut i = 0;
        while i < b.len() {
            if b[i] == b'\\' && i + 3 < b.len() && b[i + 1..i + 4].iter().all(|c| (b'0'..=b'7').contains(c)) {
                out.push(u8::from_str_radix(&s[i + 1..i + 4], 8).unwrap_or(b'?'));
                i += 4;
            } else {
                out.push(b[i]);
                i += 1;
            }
        }
        String::from_utf8_lossy(&out).into_owned()
    };
    let mut out: Vec<Mount> = Vec::new();
    for l in src.lines() {
        let f: Vec<&str> = l.split_whitespace().collect();
        if f.len() < 3 {
            continue;
        }
        let m = Mount { device: unescape(f[0]), mountpoint: unescape(f[1]), fstype: f[2].into() };
        // a path mounted twice (bind or overmount) is reported once: the last mount is the visible one
        match out.iter().position(|o| o.mountpoint == m.mountpoint) {
            Some(i) => out[i] = m,
            None => out.push(m),
        }
    }
    out
}

/// `/proc/diskstats` (sectors are 512 bytes).
pub fn parse_diskstats(src: &str) -> Vec<DiskIo> {
    src.lines()
        .filter_map(|l| {
            let f: Vec<&str> = l.split_whitespace().collect();
            if f.len() < 14 {
                return None;
            }
            let n = |i: usize| num::<u64>(f[i]).unwrap_or(0);
            Some(DiskIo {
                device: f[2].into(),
                read_ops: Some(n(3)),
                read_bytes: n(5) * 512,
                write_ops: Some(n(7)),
                write_bytes: n(9) * 512,
                in_flight: Some(n(11)),
                io_time_ms: Some(n(12)),
            })
        })
        .collect()
}

/// `/proc/net/dev`.
pub fn parse_net_dev(src: &str) -> Vec<NetIo> {
    src.lines()
        .filter_map(|l| {
            let (name, rest) = l.split_once(':')?;
            let v: Vec<u64> = rest.split_whitespace().filter_map(num).collect();
            if v.len() < 16 {
                return None;
            }
            Some(NetIo {
                interface: name.trim().into(),
                rx_bytes: v[0],
                rx_packets: v[1],
                rx_errors: v[2],
                rx_dropped: Some(v[3]),
                tx_bytes: v[8],
                tx_packets: v[9],
                tx_errors: v[10],
                tx_dropped: Some(v[11]),
            })
        })
        .collect()
}

/// cgroup v2 `cpu.max` (`max 100000` or `200000 100000`) → cores.
pub fn parse_cpu_max(src: &str) -> Option<f64> {
    let mut f = src.split_whitespace();
    let quota: f64 = f.next()?.parse().ok()?;
    let period: f64 = f.next().and_then(|p| p.parse().ok()).unwrap_or(100_000.0);
    (quota > 0.0 && period > 0.0).then(|| quota / period)
}

/// A cgroup limit in bytes; `max` and the v1 "no limit" values (≥ 2^60) are `None`.
pub fn parse_limit(src: &str) -> Option<u64> {
    num::<u64>(src).filter(|v| *v < 1 << 60)
}

impl LinuxHost {
    fn cgroup_cpu_limit(&self) -> Option<f64> {
        if let Some(v2) = self.read_opt("sys/fs/cgroup/cpu.max") {
            return parse_cpu_max(&v2);
        }
        let quota: i64 = num(&self.read_opt("sys/fs/cgroup/cpu/cpu.cfs_quota_us")?)?;
        let period: i64 = num(&self.read_opt("sys/fs/cgroup/cpu/cpu.cfs_period_us")?)?;
        (quota > 0 && period > 0).then(|| quota as f64 / period as f64)
    }

    fn cgroup_memory(&self) -> (Option<u64>, Option<u64>) {
        if self.path("sys/fs/cgroup/cgroup.controllers").exists() {
            let limit = self.read_opt("sys/fs/cgroup/memory.max").and_then(|s| parse_limit(&s));
            let usage = self.read_opt("sys/fs/cgroup/memory.current").and_then(|s| num(&s));
            return (limit, usage);
        }
        let limit = self.read_opt("sys/fs/cgroup/memory/memory.limit_in_bytes").and_then(|s| parse_limit(&s));
        let usage = self.read_opt("sys/fs/cgroup/memory/memory.usage_in_bytes").and_then(|s| num(&s));
        (limit, usage)
    }
}

impl Host for LinuxHost {
    fn root(&self) -> Option<&Path> {
        Some(&self.root)
    }

    fn processes(&self, want: ProcWant) -> R<ProcTable> {
        procfs::processes(&self.root, want)
    }

    fn process_detail(&self, p: &mut Proc) -> R<()> {
        procfs::detail(&self.root, p)
    }

    fn tcp(&self) -> R<TcpTable> {
        procfs::tcp(&self.root)
    }

    fn batteries(&self) -> R<Vec<Battery>> {
        Ok(power::sysfs(&self.root))
    }

    fn gpus(&self) -> (Vec<Gpu>, Option<CollectError>) {
        gpu::linux(&self.root)
    }

    fn command(&self, argv: &[&str], timeout: Duration) -> R<String> {
        (self.command)(argv, timeout)
    }

    fn cpu(&self) -> R<CpuStat> {
        let (times, core_times, context_switches, interrupts, _) = parse_stat(&self.read("proc/stat")?);
        Ok(CpuStat {
            logical_count: Some(core_times.len() as u64),
            times,
            core_times,
            usage: None,
            core_usage: Vec::new(),
            load: self.read_opt("proc/loadavg").and_then(|s| parse_loadavg(&s)),
            context_switches,
            interrupts,
            pressure: self.read_opt("proc/pressure/cpu").and_then(|s| parse_psi(&s)),
            cgroup_limit: self.cgroup_cpu_limit(),
        })
    }

    fn memory(&self) -> R<MemStat> {
        let vmstat = self.read_opt("proc/vmstat");
        let mut m = parse_meminfo(&self.read("proc/meminfo")?, vmstat.as_deref())
            .ok_or_else(|| CollectError::Failed("unreadable /proc/meminfo".into()))?;
        m.pressure = self.read_opt("proc/pressure/memory").and_then(|s| parse_psi(&s));
        (m.cgroup_limit, m.cgroup_usage) = self.cgroup_memory();
        Ok(m)
    }

    fn mounts(&self) -> R<Vec<Mount>> {
        let src = self.read("proc/1/mounts").or_else(|_| self.read("proc/mounts"))?;
        Ok(parse_mounts(&src))
    }

    fn fs_usage(&self, mount: &Mount) -> R<FsUsage> {
        (self.statfs)(&self.root.join(mount.mountpoint.trim_start_matches('/')))
    }

    fn disk_io(&self) -> R<Vec<DiskIo>> {
        Ok(parse_diskstats(&self.read("proc/diskstats")?))
    }

    fn net_io(&self) -> R<Vec<NetIo>> {
        // pid 1's view is the host's when KRM runs with host_root and pid: host
        let src = self.read("proc/1/net/dev").or_else(|_| self.read("proc/net/dev"))?;
        Ok(parse_net_dev(&src))
    }

    fn uptime(&self) -> R<Uptime> {
        let src = self.read("proc/uptime")?;
        let seconds = src
            .split_whitespace()
            .next()
            .and_then(num)
            .ok_or_else(|| CollectError::Failed("bad /proc/uptime".into()))?;
        let boot_time = self.read_opt("proc/stat").and_then(|s| parse_stat(&s).4);
        Ok(Uptime { seconds, boot_time })
    }

    fn temperatures(&self) -> R<Vec<Temp>> {
        let mut out = Vec::new();
        for dir in sorted_dir(&self.path("sys/class/hwmon")) {
            let chip =
                fs::read_to_string(dir.join("name")).map(|s| s.trim().to_string()).unwrap_or_else(|_| file_name(&dir));
            for input in sorted_dir(&dir).into_iter().filter(|p| {
                let n = file_name(p);
                n.starts_with("temp") && n.ends_with("_input")
            }) {
                let base = file_name(&input).trim_end_matches("_input").to_string();
                let Some(milli) = fs::read_to_string(&input).ok().and_then(|s| num::<f64>(&s)) else { continue };
                let label =
                    fs::read_to_string(dir.join(format!("{base}_label"))).map(|s| s.trim().to_string()).unwrap_or(base);
                out.push(Temp { sensor: format!("{chip}/{label}"), celsius: milli / 1000.0 });
            }
        }
        if out.is_empty() {
            for zone in sorted_dir(&self.path("sys/class/thermal"))
                .into_iter()
                .filter(|p| file_name(p).starts_with("thermal_zone"))
            {
                let Some(milli) = fs::read_to_string(zone.join("temp")).ok().and_then(|s| num::<f64>(&s)) else {
                    continue;
                };
                let kind = fs::read_to_string(zone.join("type"))
                    .map(|s| s.trim().to_string())
                    .unwrap_or_else(|_| file_name(&zone));
                out.push(Temp { sensor: format!("thermal/{kind}"), celsius: milli / 1000.0 });
            }
        }
        if out.is_empty() {
            return Err(CollectError::Unavailable("no hwmon or thermal sensors".into()));
        }
        Ok(out)
    }

    fn fds(&self) -> R<Fds> {
        let src = self.read("proc/sys/fs/file-nr")?;
        let v: Vec<u64> = src.split_whitespace().filter_map(num).collect();
        match v.as_slice() {
            [allocated, unused, max, ..] => Ok(Fds { open: allocated.saturating_sub(*unused), max: Some(*max) }),
            _ => Err(CollectError::Failed("bad /proc/sys/fs/file-nr".into())),
        }
    }
}

pub(super) fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

pub(super) fn sorted_dir(p: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> =
        fs::read_dir(p).map(|rd| rd.filter_map(|e| e.ok().map(|e| e.path())).collect()).unwrap_or_default();
    v.sort();
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parsers() {
        let (t, cores, ctxt, intr, btime) = parse_stat(
            "cpu  100 5 50 800 20 3 2 10 0 0\ncpu0 50 2 25 400 10 1 1 5 0 0\ncpu1 50 3 25 400 10 2 1 5 0 0\n\
             intr 12345 1 2\nctxt 999\nbtime 1733400000\n",
        );
        assert_eq!(t.unwrap().total(), 990.0);
        assert_eq!(cores.len(), 2);
        assert_eq!((ctxt, intr, btime), (Some(999), Some(12345), Some(1733400000)));
        assert_eq!(parse_loadavg("0.52 0.41 0.38 2/345 6789\n"), Some([0.52, 0.41, 0.38]));
        let psi = parse_psi(
            "some avg10=1.50 avg60=0.75 avg300=0.10 total=123\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n",
        )
        .unwrap();
        assert_eq!(psi.some, [1.5, 0.75, 0.1]);
        assert_eq!(psi.full, Some([0.0, 0.0, 0.0]));
        assert_eq!(parse_cpu_max("max 100000\n"), None);
        assert_eq!(parse_cpu_max("150000 100000\n"), Some(1.5));
        assert_eq!(parse_limit("max\n"), None);
        assert_eq!(parse_limit("9223372036854771712\n"), None);
        assert_eq!(parse_limit("536870912\n"), Some(536870912));
        let m = parse_mounts(
            "/dev/sda1 / ext4 rw 0 0\n/dev/sdb1 /mnt/my\\040disk xfs rw 0 0\nshm /mnt/my\\040disk tmpfs rw 0 0\n",
        );
        assert_eq!(m.len(), 2);
        assert_eq!(m[1].mountpoint, "/mnt/my disk");
        assert_eq!(m[1].fstype, "tmpfs", "the last mount on a path wins");
    }
}
