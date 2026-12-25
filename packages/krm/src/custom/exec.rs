//! Exec commands (26 §7.1): argv only, no shell. A run that takes longer than its timeout, or that KRM drops because it
//! stops, is killed with everything it started (a process group on Unix, a job object on Windows). The command gets
//! KRM's environment without `KRM_*`, which may hold the monitor's token.

use std::borrow::Cow;
use std::process::Stdio;
use std::time::{Duration, Instant};

use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::process::Command;

use super::{CustomSample, Run, clip, jsonpath, nagios, promtext};
use crate::config::custom::{ExecCommand, ExecParse, missing_secret};

const DEFAULT_MAX_OUTPUT: u64 = 1 << 20;
/// How much of stderr the status report carries.
const STDERR_BYTES: usize = 1024;
/// Prometheus samples read from one command.
const MAX_SAMPLES: usize = 10_000;

pub async fn run(c: &ExecCommand, timeout: Duration) -> Run {
    let started = Instant::now();
    let (mut samples, up, error) = match tokio::time::timeout(timeout, execute(c)).await {
        Err(_) => {
            let why = format!("killed after {timeout:?} (timeout); raise its timeout or make the command faster");
            (Vec::new(), false, Some(why))
        }
        Ok(Err(e)) => (Vec::new(), false, Some(e)),
        Ok(Ok(out)) => read(c, &out),
    };
    let up = CustomSample::of("krm.exec.up", f64::from(u8::from(up)));
    samples.extend([up, CustomSample::of("krm.exec.duration", started.elapsed().as_secs_f64())]);
    for s in &mut samples {
        // the item's labels win over what the command printed
        s.labels.retain(|(k, _)| k != "exec" && !c.labels.contains_key(k));
        s.labels.push(("exec".into(), c.name.clone()));
        s.labels.extend(c.labels.iter().map(|(k, v)| (k.clone(), v.clone())));
    }
    Run { samples, error }
}

#[derive(Debug, Default)]
struct Output {
    /// `None` when a signal ended the command.
    code: Option<i32>,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

/// The samples of a finished run, whether it was good, and what went wrong.
fn read(c: &ExecCommand, out: &Output) -> (Vec<CustomSample>, bool, Option<String>) {
    let mut samples = Vec::new();
    let Some(code) = out.code else { return (samples, false, Some("ended by a signal".into())) };
    samples.push(CustomSample::of("krm.exec.exit_code", f64::from(code)));
    let stderr = String::from_utf8_lossy(&out.stderr);
    let stdout = String::from_utf8_lossy(&out.stdout);
    if c.parse == ExecParse::Nagios {
        let (text, perf) = nagios::parse(&stdout);
        let state = if (0..=3).contains(&code) { code } else { 3 };
        samples.push(CustomSample::of("krm.exec.state", f64::from(state)));
        samples.extend(nagios::samples(perf));
        let up = (0..=2).contains(&code);
        let what = if text.is_empty() { stderr.trim() } else { &text };
        return (samples, up, (!up).then(|| format!("exit {code}: {what}")));
    }
    if code != 0 {
        return (samples, false, Some(format!("exit {code}: {}", stderr.trim())));
    }
    match parse(c, &stdout) {
        Ok(s) => {
            samples.extend(s);
            (samples, true, None)
        }
        Err(e) => (samples, false, Some(e)),
    }
}

fn parse(c: &ExecCommand, stdout: &str) -> Result<Vec<CustomSample>, String> {
    let named = |name: Cow<'static, str>, value: f64| CustomSample {
        name,
        kind: c.kind.into(),
        unit: c.unit.clone().unwrap_or_default().into(),
        labels: Vec::new(),
        value,
    };
    match c.parse {
        ExecParse::Number => {
            let t = stdout.trim();
            let v = t.parse::<f64>().map_err(|_| {
                format!("stdout is not one number: {:?}; print only the number, or set parse to json", clip(t, 80))
            })?;
            let name = c.metric.clone().map_or(Cow::Borrowed("krm.exec.value"), Cow::Owned);
            Ok(vec![named(name, v)])
        }
        ExecParse::Json => {
            let v = serde_json::from_str(stdout).map_err(|e| format!("stdout is not JSON: {e}"))?;
            json_samples(&v, &c.json_paths, named)
        }
        ExecParse::Prometheus => {
            let (s, cut) = promtext::parse(stdout, MAX_SAMPLES, |_| true)?;
            if cut > 0 {
                return Err(format!("{cut} samples over the limit of {MAX_SAMPLES} per run; print fewer"));
            }
            Ok(s)
        }
        ExecParse::Nagios => unreachable!("read before"),
    }
}

/// One sample per number each path finds.
pub fn json_samples(
    v: &serde_json::Value,
    paths: &std::collections::BTreeMap<String, String>,
    make: impl Fn(Cow<'static, str>, f64) -> CustomSample,
) -> Result<Vec<CustomSample>, String> {
    let mut out = Vec::new();
    for (name, path) in paths {
        let found = jsonpath::select(v, &jsonpath::parse(path)?).map_err(|e| format!("{name} at {path}: {e}"))?;
        for (index, n) in found {
            let s = make(Cow::Owned(name.clone()), n);
            out.push(match index {
                Some(i) => s.label("index", i),
                None => s,
            });
        }
    }
    Ok(out)
}

/// Reads to the end, keeping at most `max` bytes; whether there were more.
async fn drain(mut r: impl AsyncRead + Unpin, max: usize) -> std::io::Result<(Vec<u8>, bool)> {
    let mut kept = Vec::new();
    let mut buf = [0u8; 8192];
    let mut over = false;
    loop {
        let n = r.read(&mut buf).await?;
        if n == 0 {
            return Ok((kept, over));
        }
        let take = n.min(max - kept.len());
        kept.extend_from_slice(&buf[..take]);
        over |= take < n;
    }
}

async fn execute(c: &ExecCommand) -> Result<Output, String> {
    missing_secret(c)?;
    let program = &c.command[0];
    let mut cmd = Command::new(program);
    cmd.args(&c.command[1..]).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    for (k, _) in std::env::vars_os().filter(|(k, _)| k.to_string_lossy().to_uppercase().starts_with("KRM_")) {
        cmd.env_remove(k);
    }
    if let Some(d) = &c.cwd {
        cmd.current_dir(d);
    }
    identity(&mut cmd, c)?;
    cmd.envs(&c.env);
    #[cfg(unix)]
    cmd.process_group(0);
    let mut child = cmd.spawn().map_err(|e| match e.kind() {
        std::io::ErrorKind::NotFound => {
            format!("{program}: not found; give the full path (and check cwd). KRM runs no shell: for one, use [\"sh\", \"-c\", \"…\"]")
        }
        std::io::ErrorKind::PermissionDenied => format!("{program}: {e}; let KRM's user run it"),
        _ => format!("{program}: {e}"),
    })?;
    // dropped at the end of this function, or when the timeout drops the future
    let _tree = Tree::of(&child);
    let max = c.max_output_bytes.unwrap_or(DEFAULT_MAX_OUTPUT) as usize;
    let (stdout, stderr) = (child.stdout.take(), child.stderr.take());
    let (Some(stdout), Some(stderr)) = (stdout, stderr) else { return Err("no pipes to the command".into()) };
    let (o, e, status) = tokio::join!(drain(stdout, max), drain(stderr, STDERR_BYTES), child.wait());
    let (stdout, over) = o.map_err(|e| format!("stdout: {e}"))?;
    let (stderr, _) = e.map_err(|e| format!("stderr: {e}"))?;
    let status = status.map_err(|e| e.to_string())?;
    if over {
        return Err(format!("stdout is over {max} bytes; print less or raise max_output_bytes"));
    }
    Ok(Output { code: status.code(), stdout, stderr })
}

/// Which user the command runs as. Running anything as root is opt-in.
#[cfg(unix)]
fn identity(cmd: &mut Command, c: &ExecCommand) -> Result<(), String> {
    let me = unsafe { libc::geteuid() };
    let Some(name) = &c.run_as else {
        if me == 0 && !c.allow_root {
            return Err("KRM runs as root: set run_as to the user the command needs, or allow_root: true".into());
        }
        return Ok(());
    };
    let (uid, gid, home) = user(name)?;
    if uid == 0 && !c.allow_root {
        return Err(format!("run_as {name} is root; that needs allow_root: true"));
    }
    if uid == me {
        return Ok(());
    }
    if me != 0 {
        return Err(format!(
            "run_as {name}: only root can switch users; reinstall KRM with `krm service install --run-as root`"
        ));
    }
    // std also drops the supplementary groups when root sets a uid
    cmd.uid(uid).gid(gid).env("HOME", home).env("USER", name).env("LOGNAME", name);
    Ok(())
}

#[cfg(unix)]
fn user(name: &str) -> Result<(u32, u32, String), String> {
    let cname = std::ffi::CString::new(name).map_err(|_| "run_as holds a NUL".to_string())?;
    let mut buf = vec![0 as libc::c_char; 16 * 1024];
    let mut pw: libc::passwd = unsafe { std::mem::zeroed() };
    let mut found: *mut libc::passwd = std::ptr::null_mut();
    // SAFETY: the out-pointers and the buffer live across the call; `pw` points into `buf`, read before it drops
    let r = unsafe { libc::getpwnam_r(cname.as_ptr(), &mut pw, buf.as_mut_ptr(), buf.len(), &mut found) };
    if r != 0 || found.is_null() {
        return Err(format!("run_as {name}: no such user on this machine"));
    }
    let home = unsafe { std::ffi::CStr::from_ptr(pw.pw_dir) }.to_string_lossy().into_owned();
    Ok((pw.pw_uid, pw.pw_gid, home))
}

#[cfg(not(unix))]
fn identity(_: &mut Command, c: &ExecCommand) -> Result<(), String> {
    match &c.run_as {
        Some(u) => Err(format!("run_as {u} works on Unix only; remove it for this machine")),
        None => Ok(()),
    }
}

/// Everything the command started; dropping it kills what is left.
#[cfg(unix)]
struct Tree(Option<u32>);

#[cfg(unix)]
impl Tree {
    fn of(child: &tokio::process::Child) -> Self {
        Self(child.id())
    }
}

#[cfg(unix)]
impl Drop for Tree {
    fn drop(&mut self) {
        if let Some(pid) = self.0 {
            // SAFETY: a plain syscall. The group id stays reserved while a member lives; without one this is ESRCH
            unsafe { libc::kill(-(pid as i32), libc::SIGKILL) };
        }
    }
}

#[cfg(windows)]
struct Tree(windows::core::Owned<windows::Win32::Foundation::HANDLE>);

// SAFETY: a job handle is a kernel object id that any thread may use and close
#[cfg(windows)]
unsafe impl Send for Tree {}

#[cfg(windows)]
impl Tree {
    /// A job object that kills its processes when its last handle closes. A process the command starts in the moment
    /// before it joins the job escapes; there is no race-free way without starting it suspended.
    fn of(child: &tokio::process::Child) -> Option<Self> {
        use windows::Win32::Foundation::HANDLE;
        use windows::Win32::System::JobObjects::{
            AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation, SetInformationJobObject,
        };
        let process = HANDLE(child.raw_handle()?);
        // SAFETY: the job handle is owned from its creation; `info` outlives the call that reads it
        unsafe {
            let job = Self(windows::core::Owned::new(CreateJobObjectW(None, None).ok()?));
            let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            SetInformationJobObject(
                *job.0,
                JobObjectExtendedLimitInformation,
                (&raw const info).cast(),
                size_of_val(&info) as u32,
            )
            .ok()?;
            AssignProcessToJobObject(*job.0, process).ok()?;
            Some(job)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::semconv::Kind;
    use serde_json::json;

    fn cmd(v: serde_json::Value) -> ExecCommand {
        let mut o = json!({"name": "t", "command": ["x"]});
        o.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
        serde_json::from_value(o).unwrap()
    }

    fn done(code: i32, stdout: &str, stderr: &str) -> Output {
        Output { code: Some(code), stdout: stdout.into(), stderr: stderr.into() }
    }

    #[test]
    fn reads_every_format() {
        let (s, up, e) =
            read(&cmd(json!({"metric": "app.jobs", "unit": "{job}", "kind": "counter"})), &done(0, " 42\n", ""));
        assert!(up && e.is_none());
        assert_eq!(
            (s[1].name.as_ref(), s[1].kind, s[1].unit.as_ref(), s[1].value),
            ("app.jobs", Kind::Counter, "{job}", 42.0)
        );
        let (s, _, _) = read(&cmd(json!({})), &done(0, "1e3", ""));
        assert_eq!((s[1].name.as_ref(), s[1].value), ("krm.exec.value", 1000.0));

        let j = cmd(json!({"parse": "json", "json_paths": {"q.depth": "$.q[*].d", "ok": "$.ok"}}));
        let (s, up, _) = read(&j, &done(0, r#"{"q": [{"d": 1}, {"d": 2}], "ok": true}"#, ""));
        assert!(up);
        assert_eq!(s.iter().filter(|s| s.name == "q.depth").map(|s| s.value).collect::<Vec<_>>(), [1.0, 2.0]);
        assert_eq!(s.last().unwrap().labels, vec![("index".to_string(), "1".to_string())]);

        let (s, up, _) = read(&cmd(json!({"parse": "prometheus"})), &done(0, "a_total{x=\"1\"} 5\n", ""));
        assert!(up && s[1].name == "a_total");

        let n = cmd(json!({"parse": "nagios"}));
        let (s, up, e) = read(&n, &done(2, "CRITICAL - full | /=90%;80;85", ""));
        assert!(up && e.is_none(), "a critical state is a good run of the plugin");
        assert_eq!(s.iter().find(|s| s.name == "krm.exec.state").unwrap().value, 2.0);
        assert!(!read(&n, &done(3, "UNKNOWN - no permission", "")).1);
    }

    #[test]
    fn failures_say_why() {
        let c = cmd(json!({}));
        let (s, up, e) = read(&c, &done(7, "5", "disk on fire\n"));
        assert!(!up && e.unwrap() == "exit 7: disk on fire");
        assert_eq!((s.len(), s[0].value), (1, 7.0), "no value from a failed run");
        assert!(read(&c, &done(0, "five", "")).2.unwrap().contains("not one number"));
        assert!(read(&c, &Output::default()).2.unwrap().contains("signal"));
    }
}
