//! FreeBSD: CPU, memory, uptime, temperatures and file counts from sysctls (one `sysctl -e -i` call per read, so
//! tests replay recorded dumps); mounts, filesystem usage, disk IO and network come from `sysinfo`.

use std::collections::BTreeMap;
use std::time::{SystemTime, UNIX_EPOCH};

use super::CollectError;
use super::host::{
    Battery, CpuStat, CpuTimes, DiskIo, Fds, FsUsage, Host, MemStat, Mount, NetIo, Proc, ProcTable, ProcWant, R,
    TcpTable, Temp, Uptime,
};

/// Parsed `name=value` (or `name: value`) lines.
#[derive(Debug, Clone, Default)]
pub struct SysctlDump(BTreeMap<String, String>);

impl SysctlDump {
    pub fn parse(src: &str) -> Self {
        let mut map = BTreeMap::new();
        for line in src.lines() {
            let split = match (line.find('='), line.find(": ")) {
                (Some(e), Some(c)) => Some(if e < c { (e, 1) } else { (c, 2) }),
                (Some(e), None) => Some((e, 1)),
                (None, Some(c)) => Some((c, 2)),
                (None, None) => None,
            };
            if let Some((at, len)) = split {
                let name = line[..at].trim();
                if !name.is_empty() && !name.contains(' ') {
                    map.insert(name.to_string(), line[at + len..].trim().to_string());
                }
            }
        }
        Self(map)
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        self.0.get(name).map(String::as_str)
    }

    pub fn u64(&self, name: &str) -> Option<u64> {
        self.get(name)?.trim().parse().ok()
    }

    fn nums(&self, name: &str) -> Vec<f64> {
        self.get(name)
            .map(|v| {
                v.split(|c: char| c.is_whitespace() || c == '{' || c == '}').filter_map(|p| p.parse().ok()).collect()
            })
            .unwrap_or_default()
    }

    fn entries(&self) -> impl Iterator<Item = (&String, &String)> {
        self.0.iter()
    }
}

/// Sysctls the host reads (subtrees such as `dev.cpu` expand to every child).
pub const NAMES: &[&str] = &[
    "kern.cp_time",
    "kern.cp_times",
    "hw.ncpu",
    "vm.loadavg",
    "vm.stats.sys.v_swtch",
    "vm.stats.sys.v_intr",
    "hw.physmem",
    "hw.pagesize",
    "vm.stats.vm.v_page_size",
    "vm.stats.vm.v_free_count",
    "vm.stats.vm.v_inactive_count",
    "vm.stats.vm.v_laundry_count",
    "vfs.bufspace",
    "vm.swap_total",
    "kern.boottime",
    "dev.cpu",
    "kern.openfiles",
    "kern.maxfiles",
];

type Source = Box<dyn Fn() -> R<SysctlDump> + Send + Sync>;

pub struct FreeBsdHost {
    sysctl: Source,
    now: Box<dyn Fn() -> u64 + Send + Sync>,
    rest: Option<Box<dyn Host>>,
}

impl FreeBsdHost {
    /// `sysctl` gives the dump, `now` the Unix time, `rest` mounts, disks and network.
    pub fn new(sysctl: Source, now: Box<dyn Fn() -> u64 + Send + Sync>, rest: Option<Box<dyn Host>>) -> Self {
        Self { sysctl, now, rest }
    }

    pub fn system() -> Self {
        Self::new(
            Box::new(|| {
                let out = std::process::Command::new("sysctl").args(["-e", "-i"]).args(NAMES).output()?;
                Ok(SysctlDump::parse(&String::from_utf8_lossy(&out.stdout)))
            }),
            Box::new(|| SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)),
            Some(Box::new(super::sys::SysinfoHost::new())),
        )
    }

    fn rest(&self) -> R<&dyn Host> {
        self.rest.as_deref().ok_or_else(|| CollectError::Unavailable("not recorded".into()))
    }
}

/// FreeBSD `cp_time` order: user, nice, sys, intr, idle.
fn cp(v: &[f64]) -> CpuTimes {
    CpuTimes { user: v[0], nice: v[1], system: v[2], irq: v[3], idle: v[4], ..Default::default() }
}

impl Host for FreeBsdHost {
    fn cpu(&self) -> R<CpuStat> {
        let d = (self.sysctl)()?;
        let total = d.nums("kern.cp_time");
        if total.len() < 5 {
            return Err(CollectError::Failed("kern.cp_time missing".into()));
        }
        let per = d.nums("kern.cp_times");
        let core_times: Vec<CpuTimes> = per.as_chunks::<5>().0.iter().map(|c| cp(c)).collect();
        let load = d.nums("vm.loadavg");
        Ok(CpuStat {
            times: Some(cp(&total)),
            logical_count: d.u64("hw.ncpu").or(Some(core_times.len() as u64)),
            core_times,
            load: (load.len() >= 3).then(|| [load[0], load[1], load[2]]),
            context_switches: d.u64("vm.stats.sys.v_swtch"),
            interrupts: d.u64("vm.stats.sys.v_intr"),
            ..Default::default()
        })
    }

    fn memory(&self) -> R<MemStat> {
        let d = (self.sysctl)()?;
        let page = d.u64("vm.stats.vm.v_page_size").or_else(|| d.u64("hw.pagesize")).unwrap_or(4096);
        let pages = |n: &str| d.u64(n).map(|v| v * page);
        let total = d.u64("hw.physmem").ok_or_else(|| CollectError::Failed("hw.physmem missing".into()))?;
        let free = pages("vm.stats.vm.v_free_count").unwrap_or(0);
        let inactive = pages("vm.stats.vm.v_inactive_count").unwrap_or(0);
        let laundry = pages("vm.stats.vm.v_laundry_count").unwrap_or(0);
        let mut m = MemStat {
            total,
            free,
            available: Some(free + inactive),
            buffers: d.u64("vfs.bufspace"),
            cached: Some(inactive + laundry),
            swap_total: d.u64("vm.swap_total"),
            ..Default::default()
        };
        // swap use has no plain sysctl; sysinfo reads it through kvm
        if let Some(rest) = &self.rest
            && let Ok(s) = rest.memory()
        {
            m.swap_total = s.swap_total.or(m.swap_total);
            m.swap_free = s.swap_free;
        }
        Ok(m)
    }

    fn processes(&self, want: ProcWant) -> R<ProcTable> {
        self.rest()?.processes(want)
    }

    fn process_detail(&self, p: &mut Proc) -> R<()> {
        self.rest()?.process_detail(p)
    }

    fn tcp(&self) -> R<TcpTable> {
        self.rest()?.tcp()
    }

    fn batteries(&self) -> R<Vec<Battery>> {
        self.rest()?.batteries()
    }

    fn mounts(&self) -> R<Vec<Mount>> {
        self.rest()?.mounts()
    }

    fn fs_usage(&self, mount: &Mount) -> R<FsUsage> {
        self.rest()?.fs_usage(mount)
    }

    fn disk_io(&self) -> R<Vec<DiskIo>> {
        self.rest()?.disk_io()
    }

    fn net_io(&self) -> R<Vec<NetIo>> {
        self.rest()?.net_io()
    }

    fn uptime(&self) -> R<Uptime> {
        let d = (self.sysctl)()?;
        // `{ sec = 1733400000, usec = 123456 } Thu Dec  5 …`
        let boot = d
            .get("kern.boottime")
            .and_then(|v| v.split("sec = ").nth(1))
            .and_then(|v| v.split(|c: char| !c.is_ascii_digit()).next())
            .and_then(|v| v.parse::<u64>().ok())
            .ok_or_else(|| CollectError::Failed("kern.boottime missing".into()))?;
        Ok(Uptime { seconds: (self.now)().saturating_sub(boot) as f64, boot_time: Some(boot) })
    }

    fn temperatures(&self) -> R<Vec<Temp>> {
        let d = (self.sysctl)()?;
        let out: Vec<Temp> = d
            .entries()
            .filter_map(|(k, v)| {
                let cpu = k.strip_prefix("dev.cpu.")?.strip_suffix(".temperature")?;
                let c: f64 = v.trim_end_matches('C').trim().parse().ok()?;
                Some(Temp { sensor: format!("cpu{cpu}"), celsius: c })
            })
            .collect();
        if out.is_empty() {
            return Err(CollectError::Unavailable("no dev.cpu.N.temperature (load coretemp or amdtemp)".into()));
        }
        Ok(out)
    }

    fn fds(&self) -> R<Fds> {
        let d = (self.sysctl)()?;
        let open = d.u64("kern.openfiles").ok_or_else(|| CollectError::Failed("kern.openfiles missing".into()))?;
        Ok(Fds { open, max: d.u64("kern.maxfiles") })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_both_output_styles() {
        let d =
            SysctlDump::parse("kern.openfiles=812\nkern.maxfiles: 98304\nvm.loadavg={ 0.52 0.41 0.38 }\njunk line\n");
        assert_eq!(d.u64("kern.openfiles"), Some(812));
        assert_eq!(d.u64("kern.maxfiles"), Some(98304));
        assert_eq!(d.nums("vm.loadavg"), vec![0.52, 0.41, 0.38]);
        assert_eq!(d.get("junk line"), None);
    }
}
