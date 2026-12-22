//! The samplers a target may allow by naming their path: `py-spy` and `rbspy` (26 §6.2). KRM does not bundle them.
//! Both need ptrace: root, or `CAP_SYS_PTRACE` on Linux.

use std::process::Stdio;
use std::time::{Duration, Instant};

use serde_json::Value;
use tokio::process::Command;
use tokio::task::JoinHandle;

use super::Reading;
use crate::collect::CollectError;

/// Largest output kept of a command.
const MAX_OUTPUT: u64 = 32 << 20;

/// Runs `argv` without a shell, `limit` at most.
pub async fn run(argv: &[&str], limit: Duration) -> Result<Vec<u8>, CollectError> {
    use tokio::io::AsyncReadExt;
    let program = argv[0];
    let mut child = Command::new(program)
        .args(&argv[1..])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| CollectError::Unavailable(format!("cannot start {program}: {e}; check the path in options")))?;
    let (stdout, stderr) = (child.stdout.take().expect("piped"), child.stderr.take().expect("piped"));
    let (mut out, mut err) = (Vec::new(), Vec::new());
    let work = async {
        let (mut a, mut b) = (stdout.take(MAX_OUTPUT), stderr.take(1 << 20));
        let _ = tokio::join!(a.read_to_end(&mut out), b.read_to_end(&mut err));
        child.wait().await
    };
    let status = tokio::time::timeout(limit, work)
        .await
        .map_err(|_| {
            CollectError::Failed(format!("{program} ran longer than {limit:?}: raise options.command_timeout"))
        })?
        .map_err(|e| CollectError::Failed(format!("{program}: {e}")))?;
    if status.success() {
        return Ok(out);
    }
    let why = String::from_utf8_lossy(&err);
    let why: String = why.lines().rfind(|l| !l.trim().is_empty()).unwrap_or("no message").chars().take(300).collect();
    let lower = why.to_lowercase();
    if ["permission", "not permitted", "denied", "root"].iter().any(|w| lower.contains(w)) {
        return Err(CollectError::PermissionDenied(format!(
            "{program}: {why}; run krm as root, or add CAP_SYS_PTRACE (`krm service install --cap CAP_SYS_PTRACE`)"
        )));
    }
    Err(CollectError::Failed(format!("{program}: {why}")))
}

/// A slow reading taken in the background at its own interval. Its samples go out once, with the first run after
/// they are ready.
#[derive(Default)]
pub struct Background {
    started: Option<Instant>,
    task: Option<JoinHandle<Result<Reading, CollectError>>>,
    error: Option<CollectError>,
}

impl Background {
    /// The finished reading, if any; starts the next one when `every` has passed.
    pub async fn poll<F>(&mut self, every: Duration, start: impl FnOnce() -> F) -> Result<Option<Reading>, CollectError>
    where
        F: Future<Output = Result<Reading, CollectError>> + Send + 'static,
    {
        let mut ready = None;
        if self.task.as_ref().is_some_and(JoinHandle::is_finished) {
            match self.task.take().expect("checked").await {
                Ok(Ok(r)) => (ready, self.error) = (Some(r), None),
                Ok(Err(e)) => self.error = Some(e),
                Err(e) => self.error = Some(CollectError::Failed(e.to_string())),
            }
        }
        if self.task.is_none() && self.started.is_none_or(|t| t.elapsed() >= every) {
            self.started = Some(Instant::now());
            self.task = Some(tokio::spawn(start()));
        }
        match (&self.error, ready) {
            (Some(e), None) => Err(e.clone()),
            (_, r) => Ok(r),
        }
    }
}

impl Drop for Background {
    fn drop(&mut self) {
        if let Some(t) = &self.task {
            t.abort();
        }
    }
}

/// `py-spy dump --json` without stopping the process.
pub async fn py_spy(path: String, pid: u32, limit: Duration) -> Result<Reading, CollectError> {
    let out = run(&[&path, "dump", "--json", "--nonblocking", "--pid", &pid.to_string()], limit).await?;
    from_py_spy(&serde_json::from_slice(&out).map_err(|e| CollectError::Failed(format!("py-spy output: {e}")))?)
}

/// py-spy 0.4: an array of threads, each with `owns_gil` and `active`. Stacks are not sent.
pub fn from_py_spy(v: &Value) -> Result<Reading, CollectError> {
    let threads = v.as_array().ok_or_else(|| CollectError::Failed("py-spy printed no thread list".into()))?;
    let count = |key: &str| threads.iter().filter(|t| t[key] == true).count() as f64;
    let mut r = Reading::default();
    r.push("cpython.thread.count", &[], threads.len() as f64);
    r.push("cpython.thread.active", &[], count("active"));
    r.push("cpython.gil.holders", &[], count("owns_gil"));
    Ok(r)
}

/// `rbspy snapshot`: one stack trace.
pub async fn rbspy(path: String, pid: u32, limit: Duration) -> Result<Reading, CollectError> {
    match run(&[&path, "snapshot", "--pid", &pid.to_string()], limit).await {
        Ok(out) => Ok(from_rbspy(&String::from_utf8_lossy(&out))),
        // the process was idle, not unreadable
        Err(CollectError::Failed(e)) if e.contains("No stack trace") => Ok(from_rbspy("")),
        Err(e) => Err(e),
    }
}

/// rbspy prints the frames of one thread and says nothing about the others, so it cannot count threads (26 §6.2
/// [verify]): KRM takes that number from the OS and only the depth of the stack from here.
pub fn from_rbspy(text: &str) -> Reading {
    let frames = text.lines().filter(|l| !l.trim().is_empty() && !l.contains("No stack trace")).count();
    let mut r = Reading::default();
    r.push("ruby.thread.stack_depth", &[], frames as f64);
    r
}
