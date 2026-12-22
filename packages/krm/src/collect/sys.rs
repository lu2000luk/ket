//! macOS and Windows (and FreeBSD's disks and network) through `sysinfo`, plus a few native calls: Windows CPU
//! states and handle counts, BSD file counts through `sysctl`.

use std::sync::{LazyLock, Mutex};
use std::time::Instant;

use sysinfo::{Components, Disks, Networks, Pid, ProcessRefreshKind, ProcessStatus, System, UpdateKind, Users};

use super::CollectError;
use super::host::{
    Battery, CpuStat, DiskIo, Fds, FsUsage, Gpu, Host, MemStat, Mount, NetIo, Proc, ProcTable, ProcWant, R, TcpTable,
    Temp, Uptime, WinService,
};

pub struct SysinfoHost {
    sys: Mutex<Option<System>>,
    disks: Mutex<Option<Disks>>,
    nets: Mutex<Option<Networks>>,
    comps: Mutex<Option<Components>>,
    /// Its own `System`: the process list is large and refreshed on another schedule.
    procs: Mutex<Option<System>>,
    users: Mutex<Option<Users>>,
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
        Self {
            sys: Mutex::new(None),
            disks: Mutex::new(None),
            nets: Mutex::new(None),
            comps: Mutex::new(None),
            procs: Mutex::new(None),
            users: Mutex::new(None),
        }
    }
}

/// The steady clock of the process table.
static CLOCK: LazyLock<Instant> = LazyLock::new(Instant::now);

const DETAIL_GRANT: &str = if cfg!(windows) {
    "open handles and IO of other users' processes: reinstall with `krm service install --run-as LocalSystem`"
} else {
    "open files and IO of other users' processes: reinstall with `krm service install --run-as root`"
};

fn state_name(s: ProcessStatus) -> &'static str {
    match s {
        ProcessStatus::Run => "running",
        ProcessStatus::Idle => "idle",
        ProcessStatus::Stop | ProcessStatus::Tracing => "stopped",
        ProcessStatus::Zombie | ProcessStatus::Dead => "zombie",
        ProcessStatus::UninterruptibleDiskSleep | ProcessStatus::LockBlocked => "blocked",
        _ => "sleeping",
    }
}

impl Host for SysinfoHost {
    fn processes(&self, _: ProcWant) -> R<ProcTable> {
        let lossy = |s: &std::ffi::OsStr| s.to_string_lossy().into_owned();
        let mut table = with(&self.users, Users::new_with_refreshed_list, |users, _| {
            with(&self.procs, System::new, |s, _| {
                let once = UpdateKind::OnlyIfNotSet;
                s.refresh_processes_specifics(
                    sysinfo::ProcessesToUpdate::All,
                    true,
                    ProcessRefreshKind::nothing()
                        .with_cpu()
                        .with_memory()
                        .with_disk_usage()
                        .with_user(once)
                        .with_exe(once)
                        .with_cmd(once),
                );
                let at_s = CLOCK.elapsed().as_secs_f64();
                let procs = s.processes().values();
                // Windows counts idle CPU time as pid 0
                let procs = procs.filter(|p| p.pid().as_u32() != 0).map(|p| Proc {
                    pid: p.pid().as_u32(),
                    start: p.start_time(),
                    name: lossy(p.name()),
                    exe: p.exe().map(|e| lossy(e.as_os_str())),
                    cmdline: p.cmd().iter().map(|a| lossy(a)).collect(),
                    user: p.user_id().map(|id| match users.get_user_by_id(id) {
                        Some(u) => u.name().to_string(),
                        None => native::user_name(&id.to_string()),
                    }),
                    state: state_name(p.status()).into(),
                    cpu_s: p.accumulated_cpu_time() as f64 / 1000.0,
                    rss: p.memory(),
                    virt: p.virtual_memory(),
                    uptime_s: p.run_time() as f64,
                    ..Proc::default()
                });
                ProcTable { at_s, cpus: 0, procs: procs.collect() }
            })
        })??;
        table.cpus = std::thread::available_parallelism().map_or(1, |n| n.get() as u64);
        table.procs.sort_by_key(|p| p.pid);
        let threads = native::threads(&table.procs);
        for p in &mut table.procs {
            p.threads = threads.get(&p.pid).copied();
        }
        Ok(table)
    }

    fn process_detail(&self, p: &mut Proc) -> R<()> {
        let read = with(&self.procs, System::new, |s, _| {
            let of = s.process(Pid::from_u32(p.pid))?;
            Some((of.open_files()?, of.disk_usage()))
        })?;
        match read {
            Some((fds, io)) => {
                p.fds = Some(fds as u64);
                p.read_bytes = Some(io.total_read_bytes);
                p.write_bytes = Some(io.total_written_bytes);
                Ok(())
            }
            // the kernel's own process has neither
            None if p.pid <= 4 => Ok(()),
            None => Err(CollectError::PermissionDenied(DETAIL_GRANT.into())),
        }
    }

    fn tcp(&self) -> R<TcpTable> {
        native::tcp()
    }

    fn batteries(&self) -> R<Vec<Battery>> {
        native::batteries()
    }

    fn gpus(&self) -> (Vec<Gpu>, Option<CollectError>) {
        native::gpus()
    }

    fn windows_services(&self) -> R<Vec<WinService>> {
        native::services()
    }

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
    use std::collections::HashMap;

    use super::super::host::{Battery, CpuTimes, Fds, Gpu, Proc, R, TCP_STATES, TcpTable, WinService};
    use super::CollectError;
    use windows::Win32::Foundation::{CloseHandle, FILETIME};
    use windows::Win32::NetworkManagement::IpHelper::{
        GetExtendedTcpTable, GetTcpStatisticsEx, MIB_TCP6ROW_OWNER_PID, MIB_TCPROW_OWNER_PID, MIB_TCPSTATS_LH,
        TCP_TABLE_OWNER_PID_ALL,
    };
    use windows::Win32::Networking::WinSock::{AF_INET, AF_INET6};
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW, TH32CS_SNAPPROCESS,
    };
    use windows::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
    use windows::Win32::System::ProcessStatus::{GetPerformanceInfo, PERFORMANCE_INFORMATION};
    use windows::Win32::System::Services::{
        ENUM_SERVICE_STATUS_PROCESSW, EnumServicesStatusExW, OpenSCManagerW, OpenServiceW, QUERY_SERVICE_CONFIGW,
        QueryServiceConfig2W, QueryServiceConfigW, SC_ENUM_PROCESS_INFO, SC_HANDLE, SC_MANAGER_CONNECT,
        SC_MANAGER_ENUMERATE_SERVICE, SERVICE_AUTO_START, SERVICE_CONFIG_TRIGGER_INFO, SERVICE_QUERY_CONFIG,
        SERVICE_STATE_ALL, SERVICE_TRIGGER_INFO, SERVICE_WIN32,
    };
    use windows::Win32::System::Threading::GetSystemTimes;
    use windows::core::{Owned, PCWSTR};

    /// Service accounts are not in the user list.
    pub fn user_name(sid: &str) -> String {
        match sid {
            "S-1-5-18" => "SYSTEM",
            "S-1-5-19" => "LOCAL SERVICE",
            "S-1-5-20" => "NETWORK SERVICE",
            other => other,
        }
        .into()
    }

    pub fn threads(_: &[Proc]) -> HashMap<u32, u64> {
        let mut out = HashMap::new();
        // SAFETY: no pointers go in; the handle is closed below.
        let Ok(snap) = (unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) }) else { return out };
        let mut e = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
        // SAFETY: a valid snapshot handle and an entry with its size set.
        let mut more = unsafe { Process32FirstW(snap, &mut e) };
        while more.is_ok() {
            out.insert(e.th32ProcessID, u64::from(e.cntThreads));
            // SAFETY: as above.
            more = unsafe { Process32NextW(snap, &mut e) };
        }
        // SAFETY: the handle came from CreateToolhelp32Snapshot and is closed once.
        let _ = unsafe { CloseHandle(snap) };
        out
    }

    /// The table of one address family: a row count, then rows of `T`.
    fn tcp_rows<T: Copy>(family: u32) -> R<Vec<T>> {
        let mut size = 0u32;
        // u64 words keep the rows aligned
        let mut buf: Vec<u64> = Vec::new();
        for _ in 0..5 {
            let at = (!buf.is_empty()).then(|| buf.as_mut_ptr().cast());
            // SAFETY: `at` is null or points to `size` writable bytes.
            match unsafe { GetExtendedTcpTable(at, &mut size, false, family, TCP_TABLE_OWNER_PID_ALL, 0) } {
                0 if !buf.is_empty() => {
                    // SAFETY: the call succeeded, so the buffer starts with the row count and holds that many rows
                    // after it; both row types are 4-byte aligned plain data.
                    return Ok(unsafe {
                        let base = buf.as_ptr().cast::<u8>();
                        let rows = base.cast::<u32>().read() as usize;
                        std::slice::from_raw_parts(base.add(4).cast::<T>(), rows).to_vec()
                    });
                }
                // too small (the table may grow between the calls)
                0 | 122 => buf = vec![0; size as usize / 8 + 64],
                e => return Err(CollectError::Failed(format!("GetExtendedTcpTable failed with error {e}"))),
            }
            size = (buf.len() * 8) as u32;
        }
        Err(CollectError::Failed("the TCP table grew faster than it could be read".into()))
    }

    pub fn tcp() -> R<TcpTable> {
        // MIB_TCP_STATE 1..=12: closed, listen, syn_sent, … (12 is a connection being deleted)
        const STATES: [&str; 12] = [
            "closed",
            "listen",
            "syn_sent",
            "syn_received",
            "established",
            "fin_wait_1",
            "fin_wait_2",
            "close_wait",
            "closing",
            "last_ack",
            "time_wait",
            "closed",
        ];
        let conn = |state: u32, port: u32| {
            let name = STATES.get((state as usize).checked_sub(1)?)?;
            // the port is in network byte order in the low 16 bits
            Some(((port as u16).swap_bytes(), TCP_STATES.iter().position(|s| s == name)? as u8))
        };
        let v4 = tcp_rows::<MIB_TCPROW_OWNER_PID>(u32::from(AF_INET.0))?;
        // IPv6 may be switched off
        let v6 = tcp_rows::<MIB_TCP6ROW_OWNER_PID>(u32::from(AF_INET6.0)).unwrap_or_default();
        let mut conns: Vec<(u16, u8)> = v4.iter().filter_map(|r| conn(r.dwState, r.dwLocalPort)).collect();
        conns.extend(v6.iter().filter_map(|r| conn(r.dwState, r.dwLocalPort)));
        let retransmits = [AF_INET, AF_INET6].iter().filter_map(|f| {
            let mut s = MIB_TCPSTATS_LH::default();
            // SAFETY: a valid out-pointer.
            (unsafe { GetTcpStatisticsEx(&mut s, u32::from(f.0)) } == 0).then(|| u64::from(s.dwRetransSegs))
        });
        Ok(TcpTable { conns, retransmits: Some(retransmits.sum()), listen_drops: None })
    }

    pub fn batteries() -> R<Vec<Battery>> {
        let mut s = SYSTEM_POWER_STATUS::default();
        // SAFETY: a valid out-pointer.
        unsafe { GetSystemPowerStatus(&mut s) }.map_err(|e| CollectError::Failed(e.to_string()))?;
        // 128: no system battery, 255: unknown
        if s.BatteryFlag & 128 != 0 {
            return Ok(Vec::new());
        }
        let on_ac = s.ACLineStatus == 1;
        let state = match (s.BatteryFlag & 8 != 0, on_ac, s.BatteryLifePercent) {
            (true, ..) => "charging",
            (_, true, 100) => "full",
            (_, true, _) => "not_charging",
            _ => "discharging",
        };
        // Windows reports all batteries as one
        Ok(vec![Battery {
            name: "0".into(),
            charge: (s.BatteryLifePercent <= 100).then(|| f64::from(s.BatteryLifePercent) / 100.0),
            state: state.into(),
            time_left_s: (!on_ac && s.BatteryLifeTime != u32::MAX).then(|| f64::from(s.BatteryLifeTime)),
            ..Battery::default()
        }])
    }

    pub fn gpus() -> (Vec<Gpu>, Option<CollectError>) {
        super::super::nvml::read()
    }

    /// Starts with Windows, and not only when something triggers it.
    fn auto_start(scm: SC_HANDLE, name: PCWSTR) -> Option<bool> {
        // SAFETY: a valid manager handle and a NUL-terminated name; `Owned` closes the service handle.
        let svc = unsafe { Owned::new(OpenServiceW(scm, name, SERVICE_QUERY_CONFIG).ok()?) };
        let mut need = 0;
        let mut buf = vec![0u64; 1024]; // 8 KiB, the documented maximum
        let config = buf.as_mut_ptr().cast::<QUERY_SERVICE_CONFIGW>();
        // SAFETY: `buf` is aligned and as large as said; it is read only after success.
        let start = unsafe {
            QueryServiceConfigW(*svc, Some(config), 8192, &mut need).ok()?;
            (*config).dwStartType
        };
        if start != SERVICE_AUTO_START {
            return Some(false);
        }
        // SAFETY: as above; the byte view covers the same buffer.
        let triggers = unsafe {
            let bytes = std::slice::from_raw_parts_mut(buf.as_mut_ptr().cast::<u8>(), 8192);
            QueryServiceConfig2W(*svc, SERVICE_CONFIG_TRIGGER_INFO, Some(bytes), &mut need)
                .ok()
                .map(|()| (*buf.as_ptr().cast::<SERVICE_TRIGGER_INFO>()).cTriggers)
        };
        Some(triggers.unwrap_or(0) == 0)
    }

    pub fn services() -> R<Vec<WinService>> {
        let failed = |e: windows::core::Error| CollectError::Failed(format!("service manager: {e}"));
        // SAFETY: null names mean this machine and its active database; `Owned` closes the handle.
        let scm = unsafe {
            Owned::new(
                OpenSCManagerW(PCWSTR::null(), PCWSTR::null(), SC_MANAGER_CONNECT | SC_MANAGER_ENUMERATE_SERVICE)
                    .map_err(failed)?,
            )
        };
        let mut out = Vec::new();
        let mut resume = 0u32;
        // 256 KiB is the most one call fills; `resume` continues after it
        let mut buf = vec![0u64; 32 * 1024];
        loop {
            let (mut need, mut count) = (0, 0);
            // SAFETY: the byte view covers `buf`, which outlives every pointer read from it below.
            let r = unsafe {
                let bytes = std::slice::from_raw_parts_mut(buf.as_mut_ptr().cast::<u8>(), buf.len() * 8);
                EnumServicesStatusExW(
                    *scm,
                    SC_ENUM_PROCESS_INFO,
                    SERVICE_WIN32,
                    SERVICE_STATE_ALL,
                    Some(bytes),
                    &mut need,
                    &mut count,
                    Some(&mut resume),
                    PCWSTR::null(),
                )
            };
            let more = match r {
                Ok(()) => false,
                // ERROR_MORE_DATA
                Err(e) if e.code().0 as u32 & 0xffff == 234 && count > 0 => true,
                Err(e) => return Err(failed(e)),
            };
            // SAFETY: the call wrote `count` aligned entries at the start of `buf`.
            let entries = unsafe {
                std::slice::from_raw_parts(buf.as_ptr().cast::<ENUM_SERVICE_STATUS_PROCESSW>(), count as usize)
            };
            for e in entries {
                let state = match e.ServiceStatusProcess.dwCurrentState.0 {
                    1 => "stopped",
                    2 => "start_pending",
                    3 => "stop_pending",
                    4 => "running",
                    5 => "continue_pending",
                    6 => "pause_pending",
                    7 => "paused",
                    _ => "unknown",
                };
                // SAFETY: a NUL-terminated name inside `buf`.
                let name = unsafe { e.lpServiceName.to_string() }.unwrap_or_default();
                let auto_start = auto_start(*scm, PCWSTR(e.lpServiceName.0)).unwrap_or(false);
                out.push(WinService { name, state: state.into(), auto_start });
            }
            if !more {
                return Ok(out);
            }
        }
    }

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
    use std::collections::HashMap;

    use super::super::host::{Battery, CpuTimes, Fds, Gpu, Proc, R, TOOL_TIMEOUT, TcpTable, WinService, run_command};
    use super::super::{power, tcp};
    use super::CollectError;
    use crate::collect::freebsd::SysctlDump;

    fn tool(argv: &[&str]) -> R<String> {
        run_command(argv, TOOL_TIMEOUT)
    }

    pub fn user_name(uid: &str) -> String {
        uid.into()
    }

    #[cfg(target_os = "macos")]
    pub fn threads(procs: &[Proc]) -> HashMap<u32, u64> {
        let read = |pid: u32| {
            let mut info = std::mem::MaybeUninit::<libc::proc_taskinfo>::uninit();
            let size = size_of::<libc::proc_taskinfo>() as libc::c_int;
            // SAFETY: the buffer is as large as said; it is read only when the call filled all of it.
            let n = unsafe {
                libc::proc_pidinfo(pid as libc::c_int, libc::PROC_PIDTASKINFO, 0, info.as_mut_ptr().cast(), size)
            };
            // SAFETY: filled, see above.
            (n == size).then(|| unsafe { info.assume_init() }.pti_threadnum as u64)
        };
        procs.iter().filter_map(|p| Some((p.pid, read(p.pid)?))).collect()
    }

    #[cfg(not(target_os = "macos"))]
    pub fn threads(_: &[Proc]) -> HashMap<u32, u64> {
        let out = tool(&["ps", "-ax", "-o", "pid=,nlwp="]).unwrap_or_default();
        out.lines()
            .filter_map(|l| {
                let mut f = l.split_whitespace();
                Some((f.next()?.parse().ok()?, f.next()?.parse().ok()?))
            })
            .collect()
    }

    pub fn tcp() -> R<TcpTable> {
        tcp::netstat(tool)
    }

    pub fn batteries() -> R<Vec<Battery>> {
        if cfg!(target_os = "macos") {
            return Ok(power::parse_ioreg(&tool(&["ioreg", "-r", "-w", "0", "-c", "AppleSmartBattery"])?));
        }
        let d = SysctlDump::parse(&tool(&["sysctl", "-i", "hw.acpi.battery"])?);
        Ok(power::acpi(&d))
    }

    pub fn gpus() -> (Vec<Gpu>, Option<CollectError>) {
        if cfg!(target_os = "macos") {
            return match tool(&["ioreg", "-r", "-d", "1", "-w", "0", "-c", "IOAccelerator"]) {
                Ok(out) => (super::super::gpu::parse_ioreg(&out), None),
                Err(e) => (Vec::new(), Some(e)),
            };
        }
        (Vec::new(), Some(CollectError::Unavailable("KRM reads no GPUs on this system".into())))
    }

    pub fn services() -> R<Vec<WinService>> {
        Err(CollectError::Unavailable("Windows services need Windows".into()))
    }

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
            h.tcp().map(|_| ()),
            h.batteries().map(|_| ()),
            h.windows_services().map(|_| ()),
        ] {
            if let Err(e) = r {
                assert!(!matches!(e, CollectError::Failed(_)) || cfg!(not(windows)), "{e}");
            }
        }
        let t = h.processes(ProcWant::default()).unwrap();
        let me = t.procs.iter().find(|p| p.pid == std::process::id()).expect("this process");
        assert!(me.rss > 0 && me.exe.is_some() && !me.cmdline.is_empty() && me.user.is_some(), "{me:?}");
        let mut me = me.clone();
        h.process_detail(&mut me).unwrap();
        assert!(me.fds.unwrap() > 0, "{me:?}");
        // Linux has its own host; here it may lack `ps`
        assert!(me.threads > Some(0) || cfg!(target_os = "linux"), "{me:?}");
        if cfg!(windows) {
            assert!(!h.tcp().unwrap().conns.is_empty(), "Windows always listens somewhere");
            let services = h.windows_services().unwrap();
            assert!(services.iter().any(|s| s.auto_start && s.state == "running"), "{services:?}");
            assert!(c1.times.is_some(), "GetSystemTimes");
            assert!(h.fds().unwrap().open > 0, "handle count");
        }
    }
}
