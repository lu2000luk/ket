//! The systemd journal through `journalctl -o json --follow` (26 §7.4): its own output format is stable, while reading
//! the files needs libsystemd. The cursor of the last record is the position.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use opentelemetry_proto::tonic::common::v1::any_value;
use opentelemetry_proto::tonic::logs::v1::LogRecord;
use serde_json::{Map, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};

use super::parse::{any, attr, text};
use super::{Out, now_nanos};
use crate::config::custom::{JournaldConfig, LogStart};

const RECORDS: usize = 500;
const BYTES: usize = 256 * 1024;
const LINGER: Duration = Duration::from_millis(500);
const RESTART: Duration = Duration::from_secs(10);

/// Runs `program` (journalctl) and starts it again when it ends.
pub async fn run(program: PathBuf, cfg: JournaldConfig, host_root: Option<PathBuf>, mut out: Out) {
    if !cfg!(target_os = "linux") {
        return out.failed(Some("journald exists on Linux only; remove it for this machine".into()));
    }
    let mut cursor = out.position().and_then(|v| v.as_str().map(String::from));
    loop {
        match follow(&program, &cfg, host_root.as_deref(), &mut cursor, &mut out).await {
            Ok(()) => return,
            Err(e) => out.failed(Some(e)),
        }
        if !out.sleep(RESTART).await {
            return;
        }
    }
}

fn args(cfg: &JournaldConfig, host_root: Option<&Path>, cursor: Option<&str>) -> Vec<String> {
    let mut a: Vec<String> = ["--output=json", "--follow", "--no-pager", "--quiet"].map(String::from).into();
    if let Some(r) = host_root {
        a.push(format!("--directory={}", r.join("var/log/journal").display()));
    }
    a.push(match (cursor, cfg.start) {
        (Some(c), _) => format!("--after-cursor={c}"),
        (None, LogStart::End) => "--lines=0".into(),
        (None, LogStart::Beginning) => "--no-tail".into(),
    });
    if cursor.is_some() {
        // without it --follow would show the last ten lines only
        a.push("--no-tail".into());
    }
    a.extend(cfg.units.iter().map(|u| format!("--unit={u}")));
    a.extend(cfg.identifiers.iter().map(|i| format!("--identifier={i}")));
    a.extend(cfg.priority_max.map(|p| format!("--priority={p}")));
    a.extend(cfg.matches.iter().cloned());
    a
}

/// `Ok` when the source should stop, `Err` when journalctl ended.
async fn follow(
    program: &Path,
    cfg: &JournaldConfig,
    host_root: Option<&Path>,
    cursor: &mut Option<String>,
    out: &mut Out,
) -> Result<(), String> {
    let mut child = tokio::process::Command::new(program)
        .args(args(cfg, host_root, cursor.as_deref()))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => {
                "journalctl is not here; this machine has no systemd journal, or KRM's container lacks the program"
                    .into()
            }
            _ => format!("journalctl: {e}"),
        })?;
    let mut lines = BufReader::new(child.stdout.take().ok_or("no stdout")?).lines();
    let mut stderr = child.stderr.take().ok_or("no stderr")?;
    let (mut records, mut bytes) = (Vec::new(), 0usize);
    out.failed(None);
    loop {
        let line = tokio::select! {
            l = lines.next_line() => Some(l.map_err(|e| format!("journalctl: {e}"))?),
            _ = tokio::time::sleep(LINGER), if !records.is_empty() => None,
            _ = out.stop.changed() => return Ok(()),
        };
        let ended = matches!(line, Some(None));
        let waited = line.is_none();
        if let Some(Some(l)) = line {
            bytes += l.len();
            if let Ok(Value::Object(m)) = serde_json::from_str(&l) {
                *cursor = field(&m, "__CURSOR").or(cursor.take());
                records.push(record(&m, now_nanos()));
            }
        }
        if waited || ended || records.len() >= RECORDS || bytes >= BYTES {
            out.totals(|t| t.bytes += bytes as u64);
            bytes = 0;
            let position = cursor.clone().map(Value::String);
            if !out.send(std::mem::take(&mut records), position).await {
                return Ok(());
            }
        }
        if ended {
            let mut err = String::new();
            let _ = (&mut stderr).take(1024).read_to_string(&mut err).await;
            let err = err.trim();
            let fix = if err.to_lowercase().contains("permission") || err.contains("not seeing messages") {
                "; give KRM the group: `krm service install --group systemd-journal`"
            } else {
                ""
            };
            return Err(format!("journalctl ended: {}{fix}", if err.is_empty() { "no message" } else { err }));
        }
    }
}

/// A field as text: journalctl prints binary values as byte arrays and repeated fields as arrays of strings.
fn field(m: &Map<String, Value>, k: &str) -> Option<String> {
    match m.get(k)? {
        Value::String(s) => Some(s.clone()),
        Value::Array(a) if a.iter().all(Value::is_u64) => {
            let b: Vec<u8> = a.iter().filter_map(|v| v.as_u64().and_then(|n| u8::try_from(n).ok())).collect();
            Some(String::from_utf8_lossy(&b).into_owned())
        }
        Value::Array(a) => a.first().and_then(Value::as_str).map(String::from),
        _ => None,
    }
}

/// Journal entry → log record; syslog priorities map to OTel severities as its log data model lists them.
pub fn record(m: &Map<String, Value>, now: u64) -> LogRecord {
    let time = field(m, "__REALTIME_TIMESTAMP").and_then(|t| t.parse::<u64>().ok()).map_or(now, |us| us * 1000);
    let (severity_number, severity_text) = match field(m, "PRIORITY").as_deref() {
        Some("0") => (21, "emerg"),
        Some("1") => (19, "alert"),
        Some("2") => (18, "crit"),
        Some("3") => (17, "err"),
        Some("4") => (13, "warning"),
        Some("5") => (10, "notice"),
        Some("6") => (9, "info"),
        Some("7") => (5, "debug"),
        _ => (0, ""),
    };
    let mut attributes = Vec::new();
    for (from, to) in [
        ("_SYSTEMD_UNIT", "journald.unit"),
        ("_SYSTEMD_USER_UNIT", "journald.user_unit"),
        ("SYSLOG_IDENTIFIER", "syslog.identifier"),
        ("_EXE", "process.executable.path"),
        ("_COMM", "process.executable.name"),
        ("CONTAINER_NAME", "container.name"),
        ("_TRANSPORT", "journald.transport"),
    ] {
        attributes.extend(field(m, from).map(|v| attr(to, text(v))));
    }
    if let Some(pid) = field(m, "_PID").and_then(|p| p.parse().ok()) {
        attributes.push(attr("process.pid", any_value::Value::IntValue(pid)));
    }
    LogRecord {
        time_unix_nano: time,
        observed_time_unix_nano: now,
        severity_number,
        severity_text: severity_text.into(),
        body: any(text(field(m, "MESSAGE").unwrap_or_default())),
        attributes,
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn entries_become_records() {
        // two entries as `journalctl -o json` prints them; the second has a binary message and no unit
        let lines = [
            r#"{"__CURSOR":"s=1;i=2","__REALTIME_TIMESTAMP":"1767323045123456","PRIORITY":"3","MESSAGE":"cannot bind","_SYSTEMD_UNIT":"nginx.service","SYSLOG_IDENTIFIER":"nginx","_PID":"812","_COMM":"nginx","_TRANSPORT":"journal"}"#,
            r#"{"__CURSOR":"s=1;i=3","PRIORITY":"6","MESSAGE":[104,105,255],"SYSLOG_IDENTIFIER":["a","b"]}"#,
        ];
        let r: Vec<LogRecord> = lines
            .iter()
            .map(|l| match serde_json::from_str(l).unwrap() {
                Value::Object(m) => record(&m, 9),
                _ => unreachable!(),
            })
            .collect();
        assert_eq!((r[0].time_unix_nano, r[0].severity_number), (1_767_323_045_123_456_000, 17));
        assert_eq!(r[0].body, any(text("cannot bind")));
        assert!(r[0].attributes.contains(&attr("journald.unit", text("nginx.service"))));
        assert!(r[0].attributes.contains(&attr("process.pid", any_value::Value::IntValue(812))));
        assert_eq!((r[1].time_unix_nano, r[1].severity_number), (9, 9));
        assert_eq!(r[1].body, any(text("hi\u{fffd}")));
        assert_eq!(r[1].attributes, vec![attr("syslog.identifier", text("a"))]);
    }

    #[test]
    fn arguments() {
        let cfg: JournaldConfig = serde_json::from_str(
            r#"{"units": ["nginx.service"], "identifiers": ["cron"], "priority_max": 4, "matches": ["_UID=0"]}"#,
        )
        .unwrap();
        let a = args(&cfg, None, None);
        assert!(a.contains(&"--lines=0".to_string()) && a.contains(&"--priority=4".to_string()), "{a:?}");
        assert_eq!(a[a.len() - 1], "_UID=0");
        let a = args(&cfg, Some(Path::new("/host")), Some("s=1"));
        assert!(a.contains(&"--after-cursor=s=1".to_string()) && a.contains(&"--no-tail".to_string()), "{a:?}");
        assert!(a.iter().any(|x| x.starts_with("--directory=")));
    }
}
