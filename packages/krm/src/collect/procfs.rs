//! Linux processes and TCP connections from `/proc` under `host_root` (26 §4.3). Plain file parsers, so recorded trees
//! work on every OS.

use std::collections::HashMap;
use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use super::CollectError;
use super::host::{Proc, ProcTable, ProcWant, R, TCP_STATES, TcpTable};

/// Clock ticks per second of `/proc/<pid>/stat`: `USER_HZ`, 100 on every Linux architecture KRM ships for.
const TICKS: f64 = 100.0;
/// The kernel cuts `comm` here.
const COMM_MAX: usize = 15;

/// The grant for other users' `/proc/<pid>/{fd,io}`.
const DETAIL_GRANT: &str = "open files and IO of other users' processes need CAP_DAC_READ_SEARCH and CAP_SYS_PTRACE: \
    reinstall with `krm service install --cap CAP_DAC_READ_SEARCH --cap CAP_SYS_PTRACE` (or `--run-as root`)";

fn page_size() -> u64 {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: sysconf has no preconditions.
        let n = unsafe { libc::sysconf(libc::_SC_PAGESIZE) };
        u64::try_from(n).unwrap_or(4096)
    }
    #[cfg(not(target_os = "linux"))]
    {
        4096
    }
}

fn state_name(c: &str) -> &'static str {
    match c {
        "R" => "running",
        "D" => "blocked",
        "Z" | "X" | "x" => "zombie",
        "T" | "t" => "stopped",
        "I" => "idle",
        _ => "sleeping",
    }
}

/// A file whose text may hold a process name: the kernel writes any bytes, and can cut the name inside a character.
pub fn lossy(path: &Path) -> std::io::Result<String> {
    Ok(String::from_utf8_lossy(&fs::read(path)?).into_owned())
}

/// `/proc/<pid>/stat` with the machine's uptime (seconds) and page size.
pub fn parse_pid_stat(src: &str, uptime: f64, page: u64) -> Option<Proc> {
    // the name is in parentheses and may itself hold spaces and parentheses
    let (open, close) = (src.find('(')?, src.rfind(')')?);
    let f: Vec<&str> = src[close + 1..].split_whitespace().collect();
    let n = |i: usize| f.get(i).and_then(|v| v.parse::<u64>().ok());
    let start = n(19)?;
    Some(Proc {
        pid: src[..open].trim().parse().ok()?,
        start,
        name: src[open + 1..close].to_string(),
        state: state_name(f.first()?).into(),
        cpu_s: (n(11)? + n(12)?) as f64 / TICKS,
        threads: n(17),
        uptime_s: (uptime - start as f64 / TICKS).max(0.0),
        virt: n(20)?,
        rss: n(21)? * page,
        ..Proc::default()
    })
}

/// `/etc/passwd`: uid → name.
fn parse_passwd(src: &str) -> HashMap<&str, &str> {
    src.lines()
        .filter_map(|l| {
            let mut f = l.split(':');
            let name = f.next()?;
            Some((f.nth(1)?, name))
        })
        .collect()
}

fn basename(p: &str) -> &str {
    p.rsplit('/').next().unwrap_or(p)
}

fn cmdline(dir: &Path) -> Vec<String> {
    let raw = lossy(&dir.join("cmdline")).unwrap_or_default();
    let raw = raw.trim_end_matches(['\0', '\n']);
    if raw.is_empty() { Vec::new() } else { raw.split('\0').map(str::to_string).collect() }
}

/// The executable path: the `exe` link (own processes, or with CAP_SYS_PTRACE), else an absolute `argv[0]`.
fn exe(dir: &Path, argv: &[String]) -> Option<String> {
    fs::read_link(dir.join("exe"))
        .ok()
        .map(|p| p.to_string_lossy().trim_end_matches(" (deleted)").to_string())
        .or_else(|| argv.first().filter(|a| a.starts_with('/')).cloned())
}

pub fn processes(root: &Path, want: ProcWant) -> R<ProcTable> {
    let proc = root.join("proc");
    let at_s: f64 = fs::read_to_string(proc.join("uptime"))?
        .split_whitespace()
        .next()
        .and_then(|v| v.parse().ok())
        .ok_or_else(|| CollectError::Failed("bad /proc/uptime".into()))?;
    let cpus = super::linux::parse_stat(&fs::read_to_string(proc.join("stat"))?).1.len() as u64;
    let passwd = lossy(&root.join("etc/passwd")).unwrap_or_default();
    let users = parse_passwd(&passwd);
    let page = page_size();
    let mut procs = Vec::new();
    for e in fs::read_dir(&proc)?.flatten() {
        if !e.file_name().to_string_lossy().bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        let dir = e.path();
        // a process may end between the listing and the reads
        let Some(mut p) = lossy(&dir.join("stat")).ok().and_then(|s| parse_pid_stat(&s, at_s, page)) else {
            continue;
        };
        if let Ok(status) = lossy(&dir.join("status"))
            && let Some(uid) = status.lines().find_map(|l| l.strip_prefix("Uid:")?.split_whitespace().next())
        {
            p.user = Some(users.get(uid).copied().unwrap_or(uid).to_string());
        }
        if want.cmdline || p.name.len() >= COMM_MAX {
            p.cmdline = cmdline(&dir);
            // the character the kernel cut in half
            let cut = p.name.trim_end_matches('\u{FFFD}');
            if let Some(full) = p.cmdline.first().map(|a| basename(a)).filter(|n| n.starts_with(cut)) {
                p.name = full.to_string();
            }
        }
        if want.cmdline {
            p.exe = exe(&dir, &p.cmdline);
        }
        if want.cgroup {
            p.cgroup = lossy(&dir.join("cgroup")).ok();
        }
        procs.push(p);
    }
    if procs.is_empty() {
        return Err(CollectError::Unavailable("no processes under /proc".into()));
    }
    procs.sort_by_key(|p| p.pid);
    Ok(ProcTable { at_s, cpus, procs })
}

/// Fills the fields that cost a read each and, for other users' processes, a grant.
pub fn detail(root: &Path, p: &mut Proc) -> R<()> {
    let dir = root.join("proc").join(p.pid.to_string());
    if p.cmdline.is_empty() {
        p.cmdline = cmdline(&dir);
    }
    if p.exe.is_none() {
        p.exe = exe(&dir, &p.cmdline);
    }
    let mut denied = false;
    match fs::read_dir(dir.join("fd")) {
        Ok(d) => p.fds = Some(d.count() as u64),
        Err(e) => denied |= e.kind() == ErrorKind::PermissionDenied,
    }
    match fs::read_to_string(dir.join("io")) {
        Ok(io) => {
            let get = |k: &str| io.lines().find_map(|l| l.strip_prefix(k)?.trim().parse().ok());
            p.read_bytes = get("read_bytes:");
            p.write_bytes = get("write_bytes:");
        }
        Err(e) => denied |= e.kind() == ErrorKind::PermissionDenied,
    }
    if denied { Err(CollectError::PermissionDenied(DETAIL_GRANT.into())) } else { Ok(()) }
}

/// `/proc/net/tcp` and `tcp6`: the kernel numbers the states 01 (established) to 0B (closing) in `TCP_STATES` order;
/// 0C is a connection request, still `SYN_RECV`.
pub fn parse_net_tcp(src: &str, out: &mut Vec<(u16, u8)>) {
    for l in src.lines().skip(1) {
        let mut f = l.split_whitespace();
        let port = f.nth(1).and_then(|a| a.rsplit(':').next()).and_then(|p| u16::from_str_radix(p, 16).ok());
        let state = f.nth(1).and_then(|s| u8::from_str_radix(s, 16).ok());
        if let (Some(port), Some(state)) = (port, state) {
            let state = if state == 12 { 3 } else { state };
            if (1..=TCP_STATES.len() as u8).contains(&state) {
                out.push((port, state - 1));
            }
        }
    }
}

/// A counter of `/proc/net/snmp` or `/proc/net/netstat` (a header line of names, then a line of values).
pub fn parse_snmp(src: &str, group: &str, name: &str) -> Option<u64> {
    let mut lines = src.lines().filter(|l| l.split(':').next() == Some(group));
    let i = lines.next()?.split_whitespace().position(|n| n == name)?;
    lines.next()?.split_whitespace().nth(i)?.parse().ok()
}

pub fn tcp(root: &Path) -> R<TcpTable> {
    // pid 1's network namespace is the host's when KRM runs with host_root and pid: host
    let read = |name: &str| {
        fs::read_to_string(root.join("proc/1/net").join(name))
            .or_else(|_| fs::read_to_string(root.join("proc/net").join(name)))
    };
    let mut t = TcpTable::default();
    parse_net_tcp(&read("tcp")?, &mut t.conns);
    if let Ok(six) = read("tcp6") {
        parse_net_tcp(&six, &mut t.conns);
    }
    t.retransmits = read("snmp").ok().and_then(|s| parse_snmp(&s, "Tcp", "RetransSegs"));
    // every overflow is also counted as a drop
    t.listen_drops = read("netstat").ok().and_then(|s| parse_snmp(&s, "TcpExt", "ListenDrops"));
    Ok(t)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pid_stat_with_a_hostile_name() {
        let src = "77 (a) R (b c) S 1 77 77 0 -1 4194560 10 0 0 0 250 50 0 0 20 0 7 0 360000 104857600 2560 18446744073709551615";
        let p = parse_pid_stat(src, 7200.0, 4096).unwrap();
        assert_eq!((p.pid, p.name.as_str(), p.state.as_str()), (77, "a) R (b c", "sleeping"));
        assert_eq!((p.cpu_s, p.threads, p.uptime_s), (3.0, Some(7), 3600.0));
        assert_eq!((p.virt, p.rss), (104_857_600, 10_485_760));
        assert!(parse_pid_stat("77 (x", 1.0, 4096).is_none());
        assert!(parse_pid_stat("77 (x) S 1", 1.0, 4096).is_none());
    }

    #[test]
    fn tcp_tables_and_counters() {
        let mut v = Vec::new();
        parse_net_tcp(
            "  sl  local_address rem_address   st tx_queue\n\
             0: 00000000:1538 00000000:0000 0A 00000000:00000000\n\
             1: 0100007F:1538 0100007F:C350 01 00000000:00000000\n\
             2: 0100007F:1538 0100007F:C351 0C 00000000:00000000\n\
             junk\n",
            &mut v,
        );
        let named: Vec<(u16, &str)> = v.iter().map(|(p, s)| (*p, TCP_STATES[*s as usize])).collect();
        assert_eq!(named, vec![(5432, "listen"), (5432, "established"), (5432, "syn_received")]);
        let snmp = "Ip: Forwarding\nIp: 1\nTcp: RtoAlgorithm RetransSegs InErrs\nTcp: 1 4242 0\n";
        assert_eq!(parse_snmp(snmp, "Tcp", "RetransSegs"), Some(4242));
        assert_eq!(parse_snmp(snmp, "Tcp", "Nope"), None);
        assert_eq!(parse_snmp(snmp, "TcpExt", "RetransSegs"), None);
    }
}
