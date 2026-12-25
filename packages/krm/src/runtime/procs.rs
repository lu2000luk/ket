//! The processes behind runtime targets: listing, matching, and the basics every target gets from the OS whatever its
//! method (26 §6.1).

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use sysinfo::{Pid, ProcessRefreshKind, ProcessStatus, ProcessesToUpdate, System, UpdateKind, Users};

use crate::collect::CollectError;
use crate::config::runtimes::RuntimeMatch;
use crate::filter::Filter;

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Proc {
    pub pid: u32,
    pub parent: Option<u32>,
    /// Tells a reused pid from the process that had it before.
    pub start: u64,
    pub name: String,
    pub exe: Option<String>,
    pub cmdline: Vec<String>,
    pub user: Option<String>,
    pub cpu_s: f64,
    pub rss: u64,
    pub uptime_s: f64,
}

impl Proc {
    /// File name of the executable. Only root may read the path of another user's process on Linux: without it, the
    /// program the command line starts with, or the process name. The name alone is not enough, because it is that of
    /// the main thread (`MainThread` in Node.js) or of the script. A title such as `php-fpm: master process (…)` is no
    /// program.
    pub fn program(&self) -> &str {
        let started = || self.cmdline.first().filter(|a| !a.contains(char::is_whitespace)).map(|a| basename(a));
        self.exe.as_deref().map(basename).or_else(started).filter(|n| !n.is_empty()).unwrap_or(&self.name)
    }
}

pub fn basename(p: &str) -> &str {
    p.rsplit(['/', '\\']).next().unwrap_or(p)
}

/// What is read only for the processes a target names.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Detail {
    pub threads: Option<u64>,
    pub fds: Option<u64>,
    /// `OTEL_SERVICE_NAME`, else `service.name` of `OTEL_RESOURCE_ATTRIBUTES`.
    pub service_name: Option<String>,
    pub tmpdir: Option<PathBuf>,
}

/// Where processes come from: the running system, or a recorded list in tests.
pub trait ProcSource: Send {
    fn list(&mut self) -> Result<Vec<Proc>, CollectError>;
    fn details(&mut self, pids: &[u32]) -> HashMap<u32, Detail>;
    /// `/proc/<pid>/cgroup` (Linux).
    fn cgroup(&mut self, _pid: u32) -> Option<String> {
        None
    }
}

#[derive(Default)]
pub struct SystemProcs {
    sys: Option<System>,
    users: Option<Users>,
}

impl ProcSource for SystemProcs {
    fn list(&mut self) -> Result<Vec<Proc>, CollectError> {
        if self.sys.is_none() {
            self.sys = Some(System::new().map_err(|e| CollectError::Failed(format!("process list: {e}")))?);
        }
        let sys = self.sys.as_mut().expect("set above");
        if self.users.is_none() {
            self.users = Users::new_with_refreshed_list().ok();
        }
        let users = self.users.as_ref();
        let once = UpdateKind::OnlyIfNotSet;
        // `exec` (a start script, a container entrypoint) gives a running process another program; Windows has no exec
        let again = if cfg!(windows) { once } else { UpdateKind::Always };
        sys.refresh_processes_specifics(
            ProcessesToUpdate::All,
            true,
            ProcessRefreshKind::nothing()
                .without_tasks()
                .with_cpu()
                .with_memory()
                .with_user(once)
                .with_exe(again)
                .with_cmd(again),
        );
        let lossy = |s: &std::ffi::OsStr| s.to_string_lossy().into_owned();
        let mut out: Vec<Proc> = sys
            .processes()
            .values()
            .filter(|p| p.pid().as_u32() != 0 && !matches!(p.status(), ProcessStatus::Zombie | ProcessStatus::Dead))
            .map(|p| Proc {
                pid: p.pid().as_u32(),
                parent: p.parent().map(Pid::as_u32),
                start: p.start_time(),
                name: lossy(p.name()),
                exe: p.exe().map(|e| lossy(e.as_os_str())).filter(|e| !e.is_empty()),
                cmdline: p.cmd().iter().map(|a| lossy(a)).collect(),
                user: p.user_id().map(|id| {
                    users.and_then(|u| u.get_user_by_id(id)).map_or_else(|| id.to_string(), |u| u.name().to_string())
                }),
                cpu_s: p.accumulated_cpu_time() as f64 / 1000.0,
                rss: p.memory(),
                uptime_s: p.run_time() as f64,
            })
            .collect();
        out.sort_by_key(|p| p.pid);
        Ok(out)
    }

    fn details(&mut self, pids: &[u32]) -> HashMap<u32, Detail> {
        let Some(sys) = &mut self.sys else { return HashMap::new() };
        let again = if cfg!(windows) { UpdateKind::OnlyIfNotSet } else { UpdateKind::Always };
        let ids: Vec<Pid> = pids.iter().copied().map(Pid::from_u32).collect();
        sys.refresh_processes_specifics(
            ProcessesToUpdate::Some(&ids),
            false,
            ProcessRefreshKind::nothing().without_tasks().with_environ(again),
        );
        let threads = thread_counts(pids);
        let read = |pid: &u32| {
            let p = sys.process(Pid::from_u32(*pid))?;
            let env: Vec<String> = p.environ().iter().map(|v| v.to_string_lossy().into_owned()).collect();
            let var = |k: &str| env.iter().find_map(|v| v.strip_prefix(k)?.strip_prefix('=')).filter(|v| !v.is_empty());
            Some((
                *pid,
                Detail {
                    threads: threads.get(pid).copied(),
                    fds: p.open_files().map(|n| n as u64),
                    service_name: var("OTEL_SERVICE_NAME").map(str::to_string).or_else(|| {
                        var("OTEL_RESOURCE_ATTRIBUTES")?
                            .split(',')
                            .find_map(|kv| Some(kv.trim().strip_prefix("service.name=")?.to_string()))
                    }),
                    tmpdir: var("TMPDIR").map(PathBuf::from),
                },
            ))
        };
        pids.iter().filter_map(read).collect()
    }

    fn cgroup(&mut self, pid: u32) -> Option<String> {
        cfg!(target_os = "linux").then(|| std::fs::read_to_string(format!("/proc/{pid}/cgroup")).ok()).flatten()
    }
}

#[cfg(target_os = "linux")]
fn thread_counts(pids: &[u32]) -> HashMap<u32, u64> {
    let read = |pid: u32| {
        let s = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
        s.lines().find_map(|l| l.strip_prefix("Threads:")?.trim().parse().ok())
    };
    pids.iter().filter_map(|p| Some((*p, read(*p)?))).collect()
}

#[cfg(target_os = "macos")]
fn thread_counts(pids: &[u32]) -> HashMap<u32, u64> {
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
    pids.iter().filter_map(|p| Some((*p, read(*p)?))).collect()
}

#[cfg(windows)]
fn thread_counts(pids: &[u32]) -> HashMap<u32, u64> {
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW, TH32CS_SNAPPROCESS,
    };
    use windows::core::Owned;
    let mut out = HashMap::new();
    // SAFETY: no pointers go in; `Owned` closes the handle.
    let Ok(snap) = (unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0).map(|h| Owned::new(h)) }) else {
        return out;
    };
    let mut e = PROCESSENTRY32W { dwSize: size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
    // SAFETY: a valid snapshot handle and an entry with its size set.
    let mut more = unsafe { Process32FirstW(*snap, &mut e) };
    while more.is_ok() {
        if pids.contains(&e.th32ProcessID) {
            out.insert(e.th32ProcessID, u64::from(e.cntThreads));
        }
        // SAFETY: as above.
        more = unsafe { Process32NextW(*snap, &mut e) };
    }
    out
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn thread_counts(pids: &[u32]) -> HashMap<u32, u64> {
    let out = std::process::Command::new("ps").args(["-ax", "-o", "pid=,nlwp="]).output();
    let text = out.map(|o| String::from_utf8_lossy(&o.stdout).into_owned()).unwrap_or_default();
    text.lines()
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            Some((f.next()?.parse().ok()?, f.next()?.parse().ok()?))
        })
        .filter(|(pid, _)| pids.contains(pid))
        .collect()
}

/// The directories temp files of process `pid` may be in: its own view of `/tmp` first (containers), then the host's.
pub fn temp_dirs(root: &Path, pid: u32, tmpdir: Option<&Path>) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if cfg!(windows) {
        out.push(std::env::temp_dir());
        // a service runs as another user than the application
        let system = std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| r"C:\Windows".into());
        out.push(system.join("Temp"));
        let users = std::env::var("SystemDrive").map(|d| PathBuf::from(d + r"\Users"));
        for u in users.ok().and_then(|u| std::fs::read_dir(u).ok()).into_iter().flatten().flatten() {
            out.push(u.path().join(r"AppData\Local\Temp"));
        }
    } else {
        let bases: Vec<PathBuf> = if cfg!(target_os = "linux") {
            vec![format!("/proc/{pid}/root").into(), root.into()]
        } else {
            vec![root.into()]
        };
        for base in bases {
            for t in tmpdir.into_iter().chain([Path::new("/tmp")]) {
                out.push(base.join(t.strip_prefix("/").unwrap_or(t)));
            }
        }
        if cfg!(target_os = "macos") {
            // /var/folders/<xx>/<user>/T
            let level = |d: PathBuf| std::fs::read_dir(d).into_iter().flatten().flatten().map(|e| e.path());
            out.extend(level("/var/folders".into()).flat_map(level).map(|d| d.join("T")));
        }
    }
    let mut seen = HashSet::new();
    out.retain(|p| seen.insert(p.clone()));
    out
}

/// The pid the process sees itself as (its own pid namespace, for processes in containers).
pub fn inner_pid(pid: u32) -> u32 {
    if !cfg!(target_os = "linux") {
        return pid;
    }
    std::fs::read_to_string(format!("/proc/{pid}/status"))
        .ok()
        .and_then(|s| s.lines().find_map(|l| l.strip_prefix("NSpid:")?.split_whitespace().last()?.parse().ok()))
        .unwrap_or(pid)
}

/// Logical CPUs, what CPU shares are divided by.
pub fn cpus() -> f64 {
    static N: OnceLock<f64> = OnceLock::new();
    *N.get_or_init(|| std::thread::available_parallelism().map_or(1.0, |n| n.get() as f64))
}

/// The compiled `match` of a target.
pub struct Matcher {
    exe: Option<Filter>,
    name: Option<Filter>,
    cmdline: Option<Filter>,
    user: Option<Filter>,
    unit: Option<Filter>,
    container: Option<String>,
    pidfile: Option<PathBuf>,
}

impl Matcher {
    pub fn new(m: &RuntimeMatch, root: &Path) -> Self {
        // an invalid pattern never gets here (validated); if one did, it would match nothing
        let filter = |p: &Option<String>| {
            p.as_ref().map(|p| Filter::new(&[p.as_str()], &[]).unwrap_or_else(|_| Filter::new(&[""], &[]).unwrap()))
        };
        Self {
            exe: filter(&m.exe),
            name: filter(&m.name),
            cmdline: filter(&m.cmdline),
            user: filter(&m.user),
            unit: filter(&m.systemd_unit),
            container: m.container.clone(),
            pidfile: m.pidfile.as_ref().map(|p| root.join(p.trim_start_matches('/'))),
        }
    }

    /// The matching processes, lowest pid first.
    pub fn find<'a>(&self, all: &'a [Proc], src: &mut dyn ProcSource) -> Result<Vec<&'a Proc>, CollectError> {
        let pid: Option<u32> = match &self.pidfile {
            None => None,
            Some(f) => match std::fs::read_to_string(f) {
                Ok(s) => Some(s.trim().parse().map_err(|_| {
                    CollectError::Failed(format!("{} does not hold a process id: check match.pidfile", f.display()))
                })?),
                // no pidfile: the process is not running
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
                Err(e) => {
                    return Err(CollectError::PermissionDenied(format!(
                        "cannot read {}: {e}; let the user krm runs as read it",
                        f.display()
                    )));
                }
            },
        };
        let grouped = self.unit.is_some() || self.container.is_some();
        if grouped && !cfg!(target_os = "linux") {
            return Err(CollectError::Unavailable(
                "match.systemd_unit and match.container read Linux cgroups: use match.exe or match.cmdline here".into(),
            ));
        }
        let is = |f: &Option<Filter>, test: &dyn Fn(&Filter) -> bool| f.as_ref().is_none_or(test);
        Ok(all
            .iter()
            .filter(|p| {
                pid.is_none_or(|id| id == p.pid)
                    && is(&self.name, &|f| f.allows(&p.name))
                    && is(&self.exe, &|f| p.exe.as_deref().is_some_and(|e| f.allows(e)) || f.allows(p.program()))
                    && is(&self.cmdline, &|f| f.allows(&p.cmdline.join(" ")))
                    && is(&self.user, &|f| p.user.as_deref().is_some_and(|u| f.allows(u)))
            })
            .filter(|p| !grouped || src.cgroup(p.pid).is_some_and(|c| self.in_group(&c)))
            .collect())
    }

    fn in_group(&self, cgroup: &str) -> bool {
        let parts: Vec<&str> =
            cgroup.lines().filter_map(|l| l.splitn(3, ':').nth(2)).flat_map(|p| p.split('/')).collect();
        let unit = self.unit.as_ref().is_none_or(|f| {
            parts.iter().any(|u| f.allows(u) || u.strip_suffix(".service").is_some_and(|u| f.allows(u)))
        });
        // `docker-<id>.scope`, `cri-containerd-<id>.scope`, or the bare id
        let container = self.container.as_ref().is_none_or(|want| {
            parts.iter().any(|p| {
                let id = p.trim_end_matches(".scope").rsplit('-').next().unwrap_or(p);
                id.len() == 64 && !want.is_empty() && id.starts_with(want.as_str())
            })
        });
        unit && container
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Recorded(Vec<Proc>);
    impl ProcSource for Recorded {
        fn list(&mut self) -> Result<Vec<Proc>, CollectError> {
            Ok(self.0.clone())
        }
        fn details(&mut self, _: &[u32]) -> HashMap<u32, Detail> {
            HashMap::new()
        }
    }

    fn proc(pid: u32, exe: &str, cmd: &str) -> Proc {
        Proc {
            pid,
            name: basename(exe).into(),
            exe: Some(exe.into()),
            cmdline: cmd.split(' ').map(str::to_string).collect(),
            user: Some("app".into()),
            ..Proc::default()
        }
    }

    #[test]
    fn every_field_that_is_set_must_match() {
        let all = [
            proc(10, "/usr/bin/node", "node server.js"),
            proc(11, "/usr/bin/node", "node worker.js"),
            proc(12, "/opt/app/api", "api"),
        ];
        let find = |m: RuntimeMatch| {
            let m = Matcher::new(&m, Path::new("/"));
            m.find(&all, &mut Recorded(vec![])).unwrap().iter().map(|p| p.pid).collect::<Vec<_>>()
        };
        let s = |v: &str| Some(v.to_string());
        assert_eq!(find(RuntimeMatch { exe: s("node"), ..Default::default() }), [10, 11]);
        assert_eq!(find(RuntimeMatch { exe: s("/usr/bin/*"), cmdline: s("*worker*"), ..Default::default() }), [11]);
        assert_eq!(find(RuntimeMatch { name: s("api"), user: s("root"), ..Default::default() }), Vec::<u32>::new());
        assert_eq!(find(RuntimeMatch { pidfile: s("/no/such/file"), ..Default::default() }), Vec::<u32>::new());
    }

    #[test]
    fn a_process_whose_path_is_hidden_matches_by_its_program() {
        let hidden = |pid, name: &str, cmd: &[&str]| Proc {
            pid,
            name: name.into(),
            cmdline: cmd.iter().map(|a| a.to_string()).collect(),
            ..Proc::default()
        };
        let all = [
            hidden(1, "java", &["/opt/jdk/bin/java", "-jar", "api.jar"]),
            hidden(2, "MainThread", &["node", "server.js"]),
            hidden(3, "php-fpm8.4", &["php-fpm: master process (/etc/php-fpm.conf)"]),
            hidden(4, "java", &[]),
        ];
        let find = |exe: &str| {
            let m = Matcher::new(&RuntimeMatch { exe: Some(exe.into()), ..Default::default() }, Path::new("/"));
            m.find(&all, &mut Recorded(vec![])).unwrap().iter().map(|p| p.pid).collect::<Vec<_>>()
        };
        assert_eq!(find("java"), [1, 4]);
        assert_eq!(find("node"), [2]);
        assert_eq!(find("php-fpm*"), [3]);
        assert_eq!(find("/usr/bin/node"), Vec::<u32>::new());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_start_script_that_execs_becomes_its_program() {
        use std::io::{BufRead, BufReader, Write};
        let mut child = std::process::Command::new("sh")
            .args(["-c", "echo up; read go; exec cat"])
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let (mut stdin, mut out) = (child.stdin.take().unwrap(), BufReader::new(child.stdout.take().unwrap()));
        let mut line = String::new();
        out.read_line(&mut line).unwrap();
        let mut s = SystemProcs::default();
        let mut find = || s.list().unwrap().into_iter().find(|p| p.pid == child.id()).unwrap();
        let before = find();
        // `cat` answers once it runs
        stdin.write_all(b"go\nhi\n").unwrap();
        line.clear();
        out.read_line(&mut line).unwrap();
        let after = find();
        drop(stdin);
        child.wait().unwrap();
        assert_eq!((line.as_str(), before.start), ("hi\n", after.start));
        assert!(before.cmdline.concat().contains("exec cat"), "{before:?}");
        assert_eq!(after.cmdline, ["cat"]);
        assert_ne!(before.exe, after.exe);
    }

    #[test]
    fn units_and_containers_come_from_the_cgroup() {
        let id = "a".repeat(64);
        let m = |unit: Option<&str>, container: Option<&str>| {
            let m = RuntimeMatch {
                systemd_unit: unit.map(Into::into),
                container: container.map(Into::into),
                ..Default::default()
            };
            Matcher::new(&m, Path::new("/"))
        };
        assert!(m(Some("api"), None).in_group("0::/system.slice/api.service\n"));
        assert!(!m(Some("api"), None).in_group("0::/system.slice/web.service\n"));
        assert!(m(None, Some("aaaa")).in_group(&format!("0::/system.slice/docker-{id}.scope\n")));
        assert!(m(None, Some(&id)).in_group(&format!("1:cpu:/docker/{id}\n")));
        assert!(!m(None, Some("b")).in_group(&format!("1:cpu:/docker/{id}\n")));
    }

    #[test]
    fn this_process_has_its_basics() {
        let mut s = SystemProcs::default();
        let all = s.list().unwrap();
        let me = all.iter().find(|p| p.pid == std::process::id()).expect("this process");
        assert!(me.rss > 0 && me.exe.is_some(), "{me:?}");
        let d = &s.details(&[me.pid])[&me.pid];
        assert!(d.threads.is_some_and(|n| n > 1), "{d:?}");
        assert!(d.fds.is_some(), "{d:?}");
    }
}
