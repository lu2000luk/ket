//! `runtimes[]` (26 §6.1, #548): the language runtimes a monitor reads. Detection only lists what it finds; a runtime
//! is read once a target here names it.

use std::collections::{BTreeMap, HashSet};

use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::dur::Dur;
use crate::filter;

pub const MAX_TARGETS: usize = 256;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum Runtime {
    Java,
    Node,
    Python,
    Go,
    Dotnet,
    Beam,
    Ruby,
    Php,
    Bun,
    Deno,
    /// Any other process: only what the OS reports about it.
    Other,
}

impl Runtime {
    pub fn as_str(self) -> &'static str {
        match self {
            Runtime::Java => "java",
            Runtime::Node => "node",
            Runtime::Python => "python",
            Runtime::Go => "go",
            Runtime::Dotnet => "dotnet",
            Runtime::Beam => "beam",
            Runtime::Ruby => "ruby",
            Runtime::Php => "php",
            Runtime::Bun => "bun",
            Runtime::Deno => "deno",
            Runtime::Other => "other",
        }
    }

    /// The ways to read this runtime, in the order `auto` tries them (26 §6.2).
    pub fn methods(self) -> &'static [Method] {
        use Method::*;
        match self {
            Runtime::Java => &[Hsperfdata, Jolokia, Prometheus],
            Runtime::Node => &[Prometheus, Inspector],
            Runtime::Python => &[Prometheus, PySpy],
            Runtime::Go => &[Expvar, Pprof, Prometheus],
            Runtime::Dotnet => &[Eventpipe, DotnetCounters],
            Runtime::Beam => &[Prometheus, Distribution],
            Runtime::Ruby => &[Prometheus, Rbspy],
            Runtime::Php => &[FpmStatus, Prometheus],
            Runtime::Bun | Runtime::Deno | Runtime::Other => &[],
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "kebab-case")]
pub enum Method {
    /// The first method of the runtime that answers.
    #[default]
    Auto,
    /// Only what the OS reports: CPU, memory, threads, files, uptime.
    Process,
    Hsperfdata,
    Jolokia,
    Prometheus,
    Inspector,
    PySpy,
    Expvar,
    Pprof,
    Eventpipe,
    DotnetCounters,
    Distribution,
    Rbspy,
    FpmStatus,
}

impl Method {
    pub fn as_str(self) -> &'static str {
        match self {
            Method::Auto => "auto",
            Method::Process => "process",
            Method::Hsperfdata => "hsperfdata",
            Method::Jolokia => "jolokia",
            Method::Prometheus => "prometheus",
            Method::Inspector => "inspector",
            Method::PySpy => "py-spy",
            Method::Expvar => "expvar",
            Method::Pprof => "pprof",
            Method::Eventpipe => "eventpipe",
            Method::DotnetCounters => "dotnet-counters",
            Method::Distribution => "distribution",
            Method::Rbspy => "rbspy",
            Method::FpmStatus => "fpm-status",
        }
    }

    /// Reads an HTTP (or FastCGI) endpoint the target must name.
    pub fn needs_endpoint(self) -> bool {
        matches!(self, Method::Jolokia | Method::Prometheus | Method::Expvar | Method::Pprof | Method::FpmStatus)
    }
}

/// One runtime to read: the processes (`match` or `pid`), an `endpoint`, or both.
#[derive(Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RuntimeTarget {
    /// Name of the target, the `target` label of its series.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    pub runtime: Runtime,
    /// Which processes; every field that is set must match.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub r#match: Option<RuntimeMatch>,
    /// One process by id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub pid: Option<u32>,
    /// `http(s)://host:port[/path]`, or `fcgi://host:port` and `unix:///path/to.sock` for PHP-FPM. Without a path each
    /// method uses its usual one (`/metrics`, `/debug/vars`, `/jolokia`, `/status`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    #[serde(default)]
    pub method: Method,
    /// How often the target is read (1s..1h) [`collectors.runtimes.interval`, or 15s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// Longest one read may take (100ms..1m) [5s]. One that outlasts the interval delays the target's next read, not
    /// the other targets.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Dur>,
    /// `service.name` of the series, linking them to the service's traces and logs [the process's
    /// `OTEL_SERVICE_NAME`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(length(max = 256))]
    pub service_name: Option<String>,
    /// Endpoint credentials (values are vault references resolved by the server).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth: Option<RuntimeAuth>,
    /// Extra request headers for the endpoint (values are vault references resolved by the server).
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    #[serde(default)]
    pub options: RuntimeOptions,
}

/// Which processes a target reads. Patterns are globs, or regexes written `/…/`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct RuntimeMatch {
    /// Executable path, or its file name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exe: Option<String>,
    /// Process name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Whole command line, arguments joined by spaces (read on the machine, never sent).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cmdline: Option<String>,
    /// Owner.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    /// Path of a file that holds the process id.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pidfile: Option<String>,
    /// systemd unit (Linux); `.service` may be left out.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub systemd_unit: Option<String>,
    /// Container id or its first characters (Linux).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub container: Option<String>,
}

impl RuntimeMatch {
    /// The pattern fields that are set, by name.
    pub fn patterns(&self) -> impl Iterator<Item = (&'static str, &str)> {
        [("exe", &self.exe), ("name", &self.name), ("cmdline", &self.cmdline), ("user", &self.user)]
            .into_iter()
            .filter_map(|(k, v)| v.as_deref().map(|v| (k, v)))
    }

    pub fn is_empty(&self) -> bool {
        self == &Self::default()
    }
}

/// Basic (`username` and `password`) or bearer credentials.
#[derive(Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct RuntimeAuth {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    /// Vault reference, `vault:<secret name>`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    /// Vault reference, `vault:<secret name>`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bearer_token: Option<String>,
}

/// Settings of single methods. Anything that attaches to a process is off until it is set here.
#[derive(Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct RuntimeOptions {
    /// Most processes one target reads (the lowest pids win).
    #[schemars(range(min = 1, max = 1024))]
    pub max_processes: u32,
    /// Node.js: send `SIGUSR1` so the process opens its inspector (not on Windows).
    pub allow_inspector_signal: bool,
    /// Node.js: keep an event loop delay histogram inside the process (`perf_hooks.monitorEventLoopDelay`), needed for
    /// `nodejs.eventloop.delay.*` over the inspector.
    pub event_loop_delay: bool,
    /// Python: path of `py-spy`; setting it allows KRM to run `py-spy dump` on the process.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub py_spy_path: Option<String>,
    /// Ruby: path of `rbspy`; setting it allows KRM to run `rbspy snapshot` on the process.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rbspy_path: Option<String>,
    /// Python and Ruby: how often the sampler runs (at least 1m).
    pub sampler_interval: Dur,
    /// .NET: path of `dotnet-counters`, used when the diagnostics port does not answer.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dotnet_counters_path: Option<String>,
    /// Longest `py-spy`, `rbspy` or `dotnet-counters` may run (1s..5m).
    pub command_timeout: Dur,
    /// BEAM: node name (`app@host`); with `cookie` it allows KRM to connect as a hidden node.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node: Option<String>,
    /// BEAM: the node's cookie. Vault reference, `vault:<secret name>`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cookie: Option<String>,
    /// BEAM: port of epmd on the node's host.
    #[schemars(range(min = 1))]
    pub epmd_port: u16,
    /// BEAM: distribution port of the node; set, epmd is not asked.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub dist_port: Option<u16>,
    /// BEAM: turn on `scheduler_wall_time` in the node, needed for `beam.scheduler.utilization`.
    pub allow_scheduler_wall_time: bool,
    /// BEAM: how many ETS tables to report, largest first (0..200).
    #[schemars(range(max = 200))]
    pub ets_top: u32,
    /// PHP-FPM: the pool's `pm.status_path`, for endpoints that name no path.
    pub status_path: String,
    /// Largest HTTP answer read from the endpoint (1 KiB..256 MiB).
    #[schemars(range(min = 1024, max = 268_435_456))]
    pub max_body_bytes: u64,
}

impl Default for RuntimeOptions {
    fn default() -> Self {
        Self {
            max_processes: 16,
            allow_inspector_signal: false,
            event_loop_delay: false,
            py_spy_path: None,
            rbspy_path: None,
            sampler_interval: Dur::mins(1),
            dotnet_counters_path: None,
            command_timeout: Dur::secs(30),
            node: None,
            cookie: None,
            epmd_port: 4369,
            dist_port: None,
            allow_scheduler_wall_time: false,
            ets_top: 20,
            status_path: "/status".into(),
            max_body_bytes: 32 << 20,
        }
    }
}

// headers, credentials and the cookie never reach a log or a panic message
impl std::fmt::Debug for RuntimeTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RuntimeTarget")
            .field("name", &self.name)
            .field("runtime", &self.runtime)
            .finish_non_exhaustive()
    }
}

/// Every problem with the targets (26 §5.3).
pub fn validate(targets: &[RuntimeTarget], err: &mut impl FnMut(String, String)) {
    if targets.len() > MAX_TARGETS {
        err("runtimes".into(), format!("at most {MAX_TARGETS} targets"));
    }
    let mut names = HashSet::new();
    for (i, t) in targets.iter().enumerate() {
        let p = format!("runtimes.{i}");
        if t.name.trim().is_empty() || t.name.len() > 64 {
            err(format!("{p}.name"), "must be 1 to 64 bytes".into());
        }
        if !names.insert(&t.name) {
            err(format!("{p}.name"), format!("another target is named {:?}", t.name));
        }
        let matched = t.r#match.as_ref().is_some_and(|m| !m.is_empty());
        if !matched && t.pid.is_none() && t.endpoint.is_none() && t.options.node.is_none() {
            err(p.clone(), "set match, pid or endpoint, so KRM knows what to read".into());
        }
        if matched && t.pid.is_some() {
            err(format!("{p}.pid"), "set match or pid, not both".into());
        }
        for (k, pat) in t.r#match.iter().flat_map(RuntimeMatch::patterns) {
            if let Err(e) = filter::check_pattern(pat) {
                err(format!("{p}.match.{k}"), e);
            }
        }
        if t.interval.is_some_and(|v| !(Dur::secs(1)..=Dur::hours(1)).contains(&v)) {
            err(format!("{p}.interval"), "must be between 1s and 1h".into());
        }
        if t.timeout.is_some_and(|v| !(Dur::ms(100)..=Dur::mins(1)).contains(&v)) {
            err(format!("{p}.timeout"), "must be between 100ms and 1m".into());
        }
        method_checks(t, &p, err);
    }
}

fn method_checks(t: &RuntimeTarget, p: &str, err: &mut impl FnMut(String, String)) {
    let o = &t.options;
    let methods = t.runtime.methods();
    if !matches!(t.method, Method::Auto | Method::Process) && !methods.contains(&t.method) {
        let known: Vec<&str> = methods.iter().map(|m| m.as_str()).collect();
        err(
            format!("{p}.method"),
            format!(
                "{} is not a method of {} (use auto, process{}{})",
                t.method.as_str(),
                t.runtime.as_str(),
                if known.is_empty() { "" } else { ", " },
                known.join(", ")
            ),
        );
    }
    if let Some(ep) = &t.endpoint {
        let http = ep.starts_with("http://") || ep.starts_with("https://");
        let fcgi = t.runtime == Runtime::Php && (ep.starts_with("fcgi://") || ep.starts_with("unix:///"));
        if !http && !fcgi {
            err(
                format!("{p}.endpoint"),
                "must be an http(s) URL (PHP-FPM also takes fcgi://host:port and unix:///path/to.sock)".into(),
            );
        }
        if has_userinfo(ep) {
            err(
                format!("{p}.endpoint"),
                "holds a user name or password: put them in auth (`password: vault:<secret name>`), not in the URL"
                    .into(),
            );
        }
    } else if t.method.needs_endpoint() {
        err(format!("{p}.endpoint"), format!("the {} method needs the endpoint to read", t.method.as_str()));
    }
    let needs = |set: bool, m: Method, key: &str| {
        (t.method == m && !set).then(|| (format!("{p}.options.{key}"), format!("the {} method needs it", m.as_str())))
    };
    for (path, msg) in [
        needs(o.py_spy_path.is_some(), Method::PySpy, "py_spy_path"),
        needs(o.rbspy_path.is_some(), Method::Rbspy, "rbspy_path"),
        needs(o.dotnet_counters_path.is_some(), Method::DotnetCounters, "dotnet_counters_path"),
        needs(o.node.is_some(), Method::Distribution, "node"),
        needs(o.cookie.is_some(), Method::Distribution, "cookie"),
    ]
    .into_iter()
    .flatten()
    {
        err(path, msg);
    }
    if o.node.as_deref().is_some_and(|n| n.split_once('@').is_none_or(|(a, h)| a.is_empty() || h.is_empty())) {
        err(format!("{p}.options.node"), "must be name@host, as `node()` prints it".into());
    }
    if !(1..=1024).contains(&o.max_processes) {
        err(format!("{p}.options.max_processes"), "must be between 1 and 1024".into());
    }
    if !(Dur::mins(1)..=Dur::hours(24)).contains(&o.sampler_interval) {
        err(format!("{p}.options.sampler_interval"), "must be between 1m and 24h".into());
    }
    if !(Dur::secs(1)..=Dur::mins(5)).contains(&o.command_timeout) {
        err(format!("{p}.options.command_timeout"), "must be between 1s and 5m".into());
    }
    if o.epmd_port == 0 || o.dist_port == Some(0) {
        err(format!("{p}.options"), "ports are 1 to 65535".into());
    }
    if o.ets_top > 200 {
        err(format!("{p}.options.ets_top"), "must be between 0 and 200".into());
    }
    if !(1024..=256 << 20).contains(&o.max_body_bytes) {
        err(format!("{p}.options.max_body_bytes"), "must be between 1024 (1 KiB) and 268435456 (256 MiB)".into());
    }
    if !o.status_path.starts_with('/') {
        err(format!("{p}.options.status_path"), "must start with /".into());
    }
    if let Some(a) = &t.auth
        && a.bearer_token.is_some()
        && (a.username.is_some() || a.password.is_some())
    {
        err(format!("{p}.auth"), "set username and password, or bearer_token, not both".into());
    }
}

/// Whether a URL carries `user:password@`.
fn has_userinfo(url: &str) -> bool {
    reqwest::Url::parse(url).is_ok_and(|u| !u.username().is_empty() || u.password().is_some())
}

/// Keys whose values are secrets wherever they appear in a config.
const SECRET_KEYS: &[&str] = &["cookie", "password", "bearer_token"];

/// Replaces secret values by `…`, for anything that is printed or reported. Vault references stay readable.
pub fn mask_secrets(v: &mut serde_json::Value) {
    use serde_json::Value;
    let hide = |v: &mut Value| {
        if v.as_str().is_some_and(|s| !s.starts_with("vault:")) {
            *v = "…".into();
        }
    };
    match v {
        Value::Object(m) => {
            for (k, v) in m.iter_mut() {
                match v {
                    // an override may write the whole path as its key
                    v if SECRET_KEYS.contains(&k.rsplit('.').next().unwrap_or(k)) => hide(v),
                    Value::Object(h) if k == "headers" || k.ends_with(".headers") => h.values_mut().for_each(hide),
                    v if k.contains(".headers.") => hide(v),
                    v if v.as_str().is_some_and(has_userinfo) => hide(v),
                    v => mask_secrets(v),
                }
            }
        }
        Value::Array(a) => a.iter_mut().for_each(mask_secrets),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn problems(targets: serde_json::Value) -> String {
        let t: Vec<RuntimeTarget> = serde_json::from_value(targets).unwrap();
        let mut errs = Vec::new();
        validate(&t, &mut |p, m| errs.push(format!("{p}: {m}")));
        errs.join("\n")
    }

    #[test]
    fn good_targets_pass() {
        assert_eq!(
            problems(json!([
                {"name": "api", "runtime": "java", "match": {"exe": "java"}},
                {"name": "web", "runtime": "php", "endpoint": "unix:///run/php-fpm.sock"},
                {"name": "beam", "runtime": "beam", "method": "distribution",
                 "options": {"node": "app@web-1", "cookie": "vault:beam"}},
                {"name": "misc", "runtime": "other", "pid": 12},
            ])),
            ""
        );
    }

    #[test]
    fn bad_targets_say_what_to_change() {
        let errs = problems(json!([
            {"name": "a", "runtime": "java"},
            {"name": "a", "runtime": "node", "method": "expvar", "pid": 1, "match": {"exe": "/(/"}},
            {"name": "b", "runtime": "go", "method": "expvar", "pid": 1, "interval": "10ms"},
            {"name": "c", "runtime": "python", "method": "py-spy", "pid": 1, "endpoint": "unix:///x"},
            {"name": "d", "runtime": "beam", "options": {"node": "app", "ets_top": 900, "sampler_interval": "5s"}},
            {"name": "e", "runtime": "go", "endpoint": "http://x", "auth": {"username": "u", "bearer_token": "t"}},
            {"name": "f", "runtime": "go", "endpoint": "http://u:hunter2@x", "options": {"max_body_bytes": 10}},
        ]));
        for want in [
            "runtimes.0: set match, pid or endpoint",
            "runtimes.1.name: another target is named \"a\"",
            "runtimes.1.method: expvar is not a method of node (use auto, process, prometheus, inspector)",
            "runtimes.1.match.exe: ",
            "runtimes.1.pid: set match or pid",
            "runtimes.2.endpoint: the expvar method needs",
            "runtimes.2.interval: ",
            "runtimes.3.options.py_spy_path: the py-spy method needs it",
            "runtimes.3.endpoint: must be an http(s) URL",
            "runtimes.4.options.node: must be name@host",
            "runtimes.4.options.ets_top",
            "runtimes.4.options.sampler_interval",
            "runtimes.5.auth",
            "runtimes.6.endpoint: holds a user name or password",
            "runtimes.6.options.max_body_bytes",
        ] {
            assert!(errs.contains(want), "missing {want} in\n{errs}");
        }
    }

    #[test]
    fn secrets_are_masked_wherever_they_sit() {
        let mut v = json!({
            "runtimes": [{"headers": {"x-key": "s1"}, "auth": {"username": "u", "password": "s2"},
                          "options": {"cookie": "vault:beam"}}],
            "transport.otlp.headers": {"a": "s3"},
            "transport.otlp.headers.b": "s4",
            "transport.otlp.endpoint": "https://u:s5@otel.example",
        });
        mask_secrets(&mut v);
        let s = v.to_string();
        assert!(!s.contains("s1") && !s.contains("s2") && !s.contains("s3") && !s.contains("s4"), "{s}");
        assert!(!s.contains("s5"), "{s}");
        assert!(s.contains("vault:beam") && s.contains("\"u\""));
        let t: RuntimeTarget = serde_json::from_value(json!({"name": "a", "runtime": "beam", "pid": 1,
            "auth": {"password": "hunter2"}, "options": {"cookie": "monster"}}))
        .unwrap();
        let dbg = format!("{t:?}");
        assert!(!dbg.contains("hunter2") && !dbg.contains("monster"), "{dbg}");
    }
}
