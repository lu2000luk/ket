//! The options of custom collection (26 §7, #549): `exec`, `scrape`, `checks`, `logs` and `otlp_local`. Each struct
//! flattens the common [`CollectorConfig`], so `enabled`, `interval` and `metrics` work as for the built-in collectors;
//! a collector without items does not run. Values that may hold secrets (`env`, headers, passwords, tokens) can be
//! `vault:<name>` references, which Ket resolves when it delivers the config.

use std::collections::{BTreeMap, BTreeSet};

use regex::Regex;
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};

use super::dur::Dur;
use super::server::{CollectorConfig, Collectors, MAX_INTERVAL, ServerConfig, valid_label_key};
use crate::semconv;

/// Shortest interval of an exec command, a scrape target or a check.
pub const MIN_ITEM_INTERVAL: Dur = Dur::secs(1);
pub const MAX_EXEC: usize = 100;
pub const MAX_SCRAPE: usize = 100;
pub const MAX_CHECKS: usize = 200;
pub const MAX_LOG_FILES: usize = 50;

// ---------------------------------------------------------------------------------------------------------------
// exec

/// The `exec` collector: commands run on the machine, their output read as metrics (26 §7.1).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ExecConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Commands (at most 100, unique names).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 100))]
    pub commands: Vec<ExecCommand>,
}

/// One command. It runs without a shell: write `["sh", "-c", "…"]` when you need one.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ExecCommand {
    /// The `exec` label.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    /// Program and arguments.
    #[schemars(length(min = 1, max = 256))]
    pub command: Vec<String>,
    /// How often it runs (1s..1h) [the collector's interval, else 60s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// The command and everything it started are killed after this long; at most the interval [10s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Dur>,
    /// What stdout holds: one number, JSON read with `json_paths`, Prometheus text, or a Nagios plugin's status line
    /// and performance data [number].
    #[serde(default)]
    pub parse: ExecParse,
    /// `parse: number`: the metric to write [krm.exec.value].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(length(min = 1, max = 128))]
    pub metric: Option<String>,
    /// `parse: number` and `json`: the UCUM unit, such as `By`, `s` or `1` [none].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(length(max = 32))]
    pub unit: Option<String>,
    /// `parse: number` and `json`: `counter` for values that only grow [gauge].
    #[serde(default)]
    pub kind: CustomKind,
    /// `parse: json`: metric name to path, such as `{"queue.depth": "$.queues.mail.depth"}`. `[*]` makes one series
    /// per element with an `index` label.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub json_paths: BTreeMap<String, String>,
    /// Labels on every series of the command.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    /// Extra environment variables; a value can be a `vault:<name>` reference.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub env: BTreeMap<String, String>,
    /// Working directory [KRM's].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    /// Unix user to run as (KRM must run as root for this) [KRM's own user].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_as: Option<String>,
    /// Lets the command run as root: needed with `run_as: "root"`, or when KRM runs as root without `run_as`.
    #[serde(default)]
    pub allow_root: bool,
    /// The run fails when stdout is longer (up to 16 MiB) [1048576].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 16777216))]
    pub max_output_bytes: Option<u64>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ExecParse {
    #[default]
    Number,
    Json,
    Prometheus,
    Nagios,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CustomKind {
    #[default]
    Gauge,
    Counter,
}

impl From<CustomKind> for semconv::Kind {
    fn from(k: CustomKind) -> Self {
        match k {
            CustomKind::Gauge => semconv::Kind::Gauge,
            CustomKind::Counter => semconv::Kind::Counter,
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// scrape

/// The `scrape` collector: Prometheus, OpenMetrics or JSON endpoints (26 §7.2).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ScrapeConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Targets (at most 100, unique names).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 100))]
    pub targets: Vec<ScrapeTarget>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ScrapeTarget {
    /// The `scrape.target` label.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    /// The endpoint, such as `http://127.0.0.1:9100/metrics`; also the `scrape.url` label (without its query and
    /// credentials).
    pub url: String,
    /// How often it is scraped (1s..1h) [the collector's interval, else 30s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// Longest a scrape may take; at most the interval [5s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Dur>,
    /// `auto` goes by the response's content type [auto].
    #[serde(default)]
    pub format: ScrapeFormat,
    /// `format: json`: metric name to path, as for `exec`.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub json_paths: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auth: Option<ScrapeAuth>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tls: Option<ScrapeTls>,
    /// Prometheus-style relabel rules, run in order on every sample; the metric name is the label `__name__`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub metric_relabel: Vec<Relabel>,
    /// true: a scraped label wins over a label KRM adds. false: the scraped one is renamed `exported_<label>`.
    /// `monitor` and `host.name` are always KRM's.
    #[serde(default)]
    pub honor_labels: bool,
    /// Samples kept per scrape; more are cut and reported as an error (up to 100000) [10000].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 100000))]
    pub max_series: Option<u32>,
    /// The scrape fails when the body is longer (up to 256 MiB) [16777216].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 268435456))]
    pub max_body_bytes: Option<u64>,
    /// Labels on every series of the target.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum ScrapeFormat {
    #[default]
    Auto,
    Prometheus,
    Openmetrics,
    Json,
}

/// Credentials of a scrape target; every value can be a `vault:<name>` reference.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ScrapeAuth {
    /// Basic authentication, with `password`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    /// Sent as `Authorization: Bearer …`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub bearer: Option<String>,
    /// Extra request headers.
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ScrapeTls {
    /// PEM file with extra trusted CA certificates.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ca_file: Option<String>,
    /// Accepts any certificate.
    pub skip_verify: bool,
}

/// One relabel rule, as Prometheus' `metric_relabel_configs`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Relabel {
    /// Labels whose values, joined with `;`, the regex matches.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub source_labels: Vec<String>,
    /// Matches the whole joined value [(.*)].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub regex: Option<String>,
    pub action: RelabelAction,
    /// `replace`: the label to set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_label: Option<String>,
    /// `replace`: the new value, with `$1` for capture groups; an empty value drops the label [$1].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replacement: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum RelabelAction {
    Keep,
    Drop,
    #[default]
    Replace,
}

// ---------------------------------------------------------------------------------------------------------------
// checks

/// The `checks` collector: is a service reachable from this machine (26 §7.3).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct ChecksConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Checks (at most 200, unique names).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 200))]
    pub checks: Vec<Check>,
}

/// One check. `krm.check.up` turns 0 after `fail_after` failures in a row and 1 after one success.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Check {
    /// The `check` label.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    pub kind: CheckKind,
    /// `http`: the URL to request.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// `tcp`, `ping` and `tls`: the host name or address. `dns`: the name to look up.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    /// `tcp`: the port. `tls`: the port [443].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1))]
    pub port: Option<u16>,
    /// How often it runs (1s..1h) [the collector's interval, else 60s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub interval: Option<Dur>,
    /// Longest a run may take; at most the interval [10s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Dur>,
    /// Failures in a row before `krm.check.up` is 0 (1..100) [2].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 100))]
    pub fail_after: Option<u32>,
    /// Labels on every series of the check.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
    /// `http`: the method [GET].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub method: Option<String>,
    /// `http`: request headers; a value can be a `vault:<name>` reference.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub headers: BTreeMap<String, String>,
    /// `http`: the request body.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub body: Option<String>,
    /// `http`: accepted statuses, as codes and ranges [200-399].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(regex(pattern = r"^[1-5][0-9]{2}(-[1-5][0-9]{2})?(, ?[1-5][0-9]{2}(-[1-5][0-9]{2})?)*$"))]
    pub expect_status: Option<String>,
    /// `http`: text the first MiB of the body must hold, or a regex written `/…/`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expect_body: Option<String>,
    /// `http`: follows up to 10 redirects and checks the last response [true].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follow_redirects: Option<bool>,
    /// `http` and `tls`: accepts any certificate; `krm.check.tls.valid` still tells whether it is trusted.
    #[serde(default)]
    pub tls_skip_verify: bool,
    /// `http` and `tls`: PEM file with extra trusted CA certificates.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ca_file: Option<String>,
    /// `tls`: the server name to ask for [the host].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sni: Option<String>,
    /// `tcp`: text to send after connecting.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub send: Option<String>,
    /// `tcp`: text the answer must hold. `dns`: text one of the records must hold. Or a regex written `/…/`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expect: Option<String>,
    /// `ping`: echo requests per run (1..20) [3].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 20))]
    pub count: Option<u32>,
    /// `dns`: the record type [A].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub r#type: Option<DnsType>,
    /// `dns`: the server to ask, `ip` or `ip:port` [the system's].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server: Option<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum CheckKind {
    #[default]
    Http,
    Tcp,
    Ping,
    Dns,
    Tls,
}

impl CheckKind {
    pub fn as_str(self) -> &'static str {
        match self {
            CheckKind::Http => "http",
            CheckKind::Tcp => "tcp",
            CheckKind::Ping => "ping",
            CheckKind::Dns => "dns",
            CheckKind::Tls => "tls",
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "UPPERCASE")]
pub enum DnsType {
    #[default]
    A,
    Aaaa,
    Caa,
    Cname,
    Mx,
    Ns,
    Ptr,
    Soa,
    Srv,
    Txt,
}

// ---------------------------------------------------------------------------------------------------------------
// logs

/// The `logs` collector: tails files, the systemd journal and Windows event channels (26 §7.4).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct LogsConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// Files to tail (at most 50 entries, unique names).
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 50))]
    pub files: Vec<LogFile>,
    /// The systemd journal (Linux).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub journald: Option<JournaldConfig>,
    /// The Windows Event Log.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub windows: Option<WinlogConfig>,
    /// How often files are looked at (100ms..1m) [1s].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub poll_interval: Option<Dur>,
    /// How long a rotated file is still read after its last line (1s..1h) [30s].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rotate_wait: Option<Dur>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct LogFile {
    /// The `krm.log` attribute.
    #[schemars(length(min = 1, max = 64))]
    pub name: String,
    /// Paths or globs, such as `/var/log/nginx/*.log`. Compressed files are skipped.
    #[schemars(length(min = 1, max = 32))]
    pub paths: Vec<String>,
    /// Where a file without a saved position starts the first time KRM sees it. Files that appear later are always
    /// read from their beginning [end].
    #[serde(default)]
    pub start: LogStart,
    /// Joins lines that belong together, such as stack traces.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub multiline: Option<Multiline>,
    /// How a line becomes fields [none].
    #[serde(default)]
    pub parse: LogParse,
    /// `parse: regex`: the pattern; named groups become fields.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub regex: Option<String>,
    /// The field that holds the severity, or a regex written `/…/` whose first group finds it in the line
    /// [`level`, `severity` and the like].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub severity_from: Option<String>,
    /// Regexes; only records that match one are kept [all].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub include: Vec<String>,
    /// Regexes; records that match one are dropped [none].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub exclude: Vec<String>,
    /// Longer lines are cut and marked `krm.log.truncated` (256..1048576) [16384].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 256, max = 1048576))]
    pub max_line_bytes: Option<u32>,
    /// Lines read per second; a faster file is read later, not dropped (1..1000000) [1000].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 1000000))]
    pub rate_limit: Option<u32>,
    /// `service.name` of the records [krm].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(length(min = 1, max = 128))]
    pub service: Option<String>,
    /// Attributes on every record.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub labels: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum LogStart {
    #[default]
    End,
    Beginning,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Multiline {
    /// A regex that matches the first line of a record; other lines join the record before them.
    pub start_pattern: String,
    /// Lines per record at most (1..10000) [500].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1, max = 10000))]
    pub max_lines: Option<u32>,
    /// A record is complete when no line followed for this long (100ms..1m) [2s].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timeout: Option<Dur>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "lowercase")]
pub enum LogParse {
    #[default]
    None,
    Json,
    Logfmt,
    Regex,
}

/// The systemd journal, read through `journalctl --follow`. Every filter that is set must match.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct JournaldConfig {
    /// Units, such as `nginx.service` or `app-*` [all].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub units: Vec<String>,
    /// Syslog identifiers [all].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub identifiers: Vec<String>,
    /// Least severe priority kept: 0 (emerg) to 7 (debug) [7].
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 0, max = 7))]
    pub priority_max: Option<u8>,
    /// Journal field matches, `FIELD=value` [none].
    #[serde(skip_serializing_if = "Vec::is_empty")]
    #[schemars(length(max = 64))]
    pub matches: Vec<String>,
    /// Where to start the first time [end].
    pub start: LogStart,
}

/// Windows event channels.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct WinlogConfig {
    /// Channels, such as `System`, `Application` or `Security` (which needs the "Event Log Readers" group).
    #[schemars(length(min = 1, max = 64))]
    pub channels: Vec<String>,
    /// XPath that selects events, such as `*[System[Level<=3]]` [*].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub xpath: Option<String>,
    /// Where to start the first time [end].
    #[serde(default)]
    pub start: LogStart,
}

// ---------------------------------------------------------------------------------------------------------------
// otlp_local

/// The `otlp_local` collector: an OTLP receiver on this machine. What it gets carries the monitor's labels, waits in
/// KRM's buffer while Ket is away, and goes where KRM's own data goes (26 §7.5). Off by default.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(default)]
pub struct OtlpLocalConfig {
    #[serde(flatten)]
    pub base: CollectorConfig,
    /// OTLP/HTTP address, or `off` [127.0.0.1:4318]. There is no authentication: anyone who reaches the address can
    /// send.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub http: Option<String>,
    /// OTLP/gRPC address, usually `127.0.0.1:4317`, or `off` [off].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub grpc: Option<String>,
    /// Larger requests are refused with 413 (up to 64 MiB) [4194304].
    #[serde(skip_serializing_if = "Option::is_none")]
    #[schemars(range(min = 1024, max = 67108864))]
    pub max_body_bytes: Option<u32>,
}

impl OtlpLocalConfig {
    fn addr(v: Option<&str>, default: Option<&str>) -> Option<String> {
        v.or(default).filter(|a| *a != "off").map(String::from)
    }
    pub fn http_addr(&self) -> Option<String> {
        Self::addr(self.http.as_deref(), Some("127.0.0.1:4318"))
    }
    pub fn grpc_addr(&self) -> Option<String> {
        Self::addr(self.grpc.as_deref(), None)
    }
}

// ---------------------------------------------------------------------------------------------------------------

/// The collectors this module configures.
pub const CUSTOM: &[&str] = &["exec", "scrape", "checks", "logs", "otlp_local"];

/// Whether `name` has anything to do: item collectors run once they have an item.
pub fn configured(c: &Collectors, name: &str) -> bool {
    match name {
        "exec" => !c.exec.commands.is_empty(),
        "scrape" => !c.scrape.targets.is_empty(),
        "checks" => !c.checks.checks.is_empty(),
        "logs" => !c.logs.files.is_empty() || c.logs.journald.is_some() || c.logs.windows.is_some(),
        _ => true,
    }
}

/// Text, or a regex written `/…/`, to look for.
#[derive(Debug, Clone)]
pub enum Expect {
    Text(String),
    Regex(Regex),
}

impl Expect {
    pub fn parse(s: &str) -> Result<Self, String> {
        match slashed(s) {
            Some(re) => Regex::new(re).map(Expect::Regex).map_err(|e| format!("bad regex: {e}")),
            None => Ok(Expect::Text(s.to_string())),
        }
    }
    pub fn matches(&self, hay: &str) -> bool {
        match self {
            Expect::Text(t) => hay.contains(t.as_str()),
            Expect::Regex(r) => r.is_match(hay),
        }
    }
}

/// The inside of `/…/`.
pub fn slashed(s: &str) -> Option<&str> {
    (s.len() >= 2).then(|| s.strip_prefix('/')?.strip_suffix('/')).flatten()
}

/// `200-399, 418` → ranges.
pub fn status_ranges(s: &str) -> Result<Vec<(u16, u16)>, String> {
    s.split(',')
        .map(|part| {
            let (a, b) = part.trim().split_once('-').unwrap_or((part.trim(), part.trim()));
            match (a.trim().parse::<u16>(), b.trim().parse::<u16>()) {
                (Ok(a), Ok(b)) if (100..=599).contains(&a) && (a..=599).contains(&b) => Ok((a, b)),
                _ => Err(format!("{:?} is not a status or a range such as 200-399", part.trim())),
            }
        })
        .collect()
}

pub fn valid_metric_name(n: &str) -> bool {
    let mut chars = n.chars();
    n.len() <= 128
        && chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || "_.:-/".contains(c))
}

type Err<'a> = &'a mut dyn FnMut(String, String);

fn names<'a>(err: Err<'_>, base: &str, max: usize, all: impl Iterator<Item = &'a str>) {
    let mut seen = BTreeSet::new();
    let mut n = 0;
    for (i, name) in all.enumerate() {
        n += 1;
        if name.is_empty() || name.len() > 64 || name.contains('\0') {
            err(format!("{base}.{i}.name"), "must be 1 to 64 bytes".into());
        } else if !seen.insert(name) {
            err(format!("{base}.{i}.name"), format!("{name:?} is used twice; names are unique"));
        }
    }
    if n > max {
        err(base.into(), format!("at most {max} entries"));
    }
}

fn timing(err: Err<'_>, path: &str, interval: Option<Dur>, inherited: Dur, timeout: Option<Dur>) {
    let iv = interval.unwrap_or(inherited);
    if !(MIN_ITEM_INTERVAL..=MAX_INTERVAL).contains(&iv) {
        err(format!("{path}.interval"), "must be between 1s and 1h".into());
    } else if timeout.is_some_and(|t| t.as_ms() == 0 || t > iv) {
        err(format!("{path}.timeout"), "must be above 0 and at most the interval".into());
    }
}

fn labels(err: Err<'_>, path: &str, labels: &BTreeMap<String, String>) {
    if labels.len() > 32 {
        err(format!("{path}.labels"), "at most 32 labels".into());
    }
    for (k, v) in labels {
        if !valid_label_key(k) || ["monitor", "host.name"].contains(&k.as_str()) {
            err(
                format!("{path}.labels.{k}"),
                "keys are [A-Za-z_][A-Za-z0-9_.]*, at most 64 bytes, not monitor or host.name".into(),
            );
        }
        if v.len() > 256 || v.contains('\0') {
            err(format!("{path}.labels.{k}"), "values are at most 256 bytes, no NUL".into());
        }
    }
}

fn json_paths(err: Err<'_>, path: &str, paths: &BTreeMap<String, String>, wanted: bool) {
    if wanted && paths.is_empty() {
        err(
            format!("{path}.json_paths"),
            "name at least one metric and its path, such as {\"depth\": \"$.depth\"}".into(),
        );
    }
    if paths.len() > 256 {
        err(format!("{path}.json_paths"), "at most 256 paths".into());
    }
    for (name, p) in paths {
        custom_name(err, &format!("{path}.json_paths.{name}"), name);
        if let Err(e) = crate::custom::jsonpath::parse(p) {
            err(format!("{path}.json_paths.{name}"), e);
        }
    }
}

fn custom_name(err: Err<'_>, path: &str, name: &str) {
    if !valid_metric_name(name) {
        err(path.into(), format!("{name:?} is not a metric name ([A-Za-z_][A-Za-z0-9_.:/-]*, at most 128 bytes)"));
    } else if semconv::metric(name).is_some_and(|m| m.name != "krm.exec.value") {
        err(path.into(), format!("{name} is one of KRM's own metrics; use another name"));
    }
}

fn regex(err: Err<'_>, path: String, src: &str) {
    if let Err(e) = Regex::new(src) {
        err(path, format!("bad regex: {e}"));
    }
}

fn headers(err: Err<'_>, path: &str, h: &BTreeMap<String, String>) {
    for (k, v) in h {
        if reqwest::header::HeaderName::try_from(k.as_str()).is_err()
            || reqwest::header::HeaderValue::try_from(v.as_str()).is_err()
        {
            err(format!("{path}.{k}"), "is not a valid HTTP header".into());
        }
    }
}

fn http_url(u: &str) -> bool {
    reqwest::Url::parse(u).is_ok_and(|u| ["http", "https"].contains(&u.scheme()) && u.has_host())
}

/// Every rule of the custom collectors, as `path: message` pairs (the server mirrors them in `Ket.Krm.Config.Custom`).
pub fn validate(c: &Collectors, err: Err<'_>) {
    for name in CUSTOM {
        let Some(cc) = c.get(name) else { continue };
        if cc.deadline.is_some() {
            err(format!("collectors.{name}.deadline"), "has no effect here; set the timeout of each item".into());
        }
        for (m, mc) in &cc.metrics {
            if mc.interval.is_some() {
                err(format!("collectors.{name}.metrics.{m}.interval"), "set the interval of the item instead".into());
            }
        }
    }
    exec(&c.exec, err);
    scrape(&c.scrape, err);
    checks(&c.checks, err);
    logs(&c.logs, err);
    let o = &c.otlp_local;
    for (key, v) in [("http", o.http_addr()), ("grpc", o.grpc_addr())] {
        if let Some(a) = v
            && a.parse::<std::net::SocketAddr>().is_err()
        {
            err(
                format!("collectors.otlp_local.{key}"),
                format!("{a:?} is not an address such as 127.0.0.1:4318, or off"),
            );
        }
    }
    if o.base.enabled == Some(true) && o.http_addr().is_none() && o.grpc_addr().is_none() {
        err("collectors.otlp_local".into(), "set http or grpc to an address, or enabled to false".into());
    }
    if o.max_body_bytes.is_some_and(|n| !(1024..=64 << 20).contains(&n)) {
        err("collectors.otlp_local.max_body_bytes".into(), "must be between 1 KiB and 64 MiB".into());
    }
}

fn exec(c: &ExecConfig, err: Err<'_>) {
    let base = "collectors.exec.commands";
    names(err, base, MAX_EXEC, c.commands.iter().map(|c| c.name.as_str()));
    for (i, x) in c.commands.iter().enumerate() {
        let path = format!("{base}.{i}");
        if x.command.first().is_none_or(|p| p.is_empty()) {
            err(format!("{path}.command"), "name the program, then its arguments".into());
        }
        if x.command.len() > 256 || x.command.iter().any(|a| a.contains('\0')) {
            err(format!("{path}.command"), "at most 256 arguments, no NUL".into());
        }
        timing(err, &path, x.interval, c.base.interval.unwrap_or(Dur::mins(1)), x.timeout);
        labels(err, &path, &x.labels);
        json_paths(err, &path, &x.json_paths, x.parse == ExecParse::Json);
        if let Some(m) = &x.metric {
            custom_name(err, &format!("{path}.metric"), m);
        }
        for (k, v) in &x.env {
            if k.is_empty() || k.contains(['=', '\0']) || v.contains('\0') {
                err(format!("{path}.env.{k}"), "is not a valid environment variable".into());
            }
        }
        if x.run_as.as_deref() == Some("root") && !x.allow_root {
            err(format!("{path}.run_as"), "running as root needs allow_root: true".into());
        }
        if x.run_as.as_deref() == Some("") {
            err(format!("{path}.run_as"), "must be a user name".into());
        }
        if x.max_output_bytes.is_some_and(|n| !(1..=16 << 20).contains(&n)) {
            err(format!("{path}.max_output_bytes"), "must be between 1 byte and 16 MiB".into());
        }
    }
}

fn scrape(c: &ScrapeConfig, err: Err<'_>) {
    let base = "collectors.scrape.targets";
    names(err, base, MAX_SCRAPE, c.targets.iter().map(|t| t.name.as_str()));
    for (i, t) in c.targets.iter().enumerate() {
        let path = format!("{base}.{i}");
        if !http_url(&t.url) {
            err(format!("{path}.url"), "must be an http(s) URL such as http://127.0.0.1:9100/metrics".into());
        }
        timing(err, &path, t.interval, c.base.interval.unwrap_or(Dur::secs(30)), t.timeout);
        labels(err, &path, &t.labels);
        json_paths(err, &path, &t.json_paths, t.format == ScrapeFormat::Json);
        if let Some(a) = &t.auth {
            headers(err, &format!("{path}.auth.headers"), &a.headers);
            if a.password.is_some() != a.username.is_some() {
                err(format!("{path}.auth"), "set username and password together".into());
            }
            if a.bearer.is_some() && a.username.is_some() {
                err(format!("{path}.auth"), "set either bearer or username and password".into());
            }
        }
        for (j, r) in t.metric_relabel.iter().enumerate() {
            let rp = format!("{path}.metric_relabel.{j}");
            if let Some(re) = &r.regex {
                regex(err, format!("{rp}.regex"), re);
            }
            if r.action == RelabelAction::Replace && r.target_label.as_deref().is_none_or(str::is_empty) {
                err(format!("{rp}.target_label"), "replace needs a target_label".into());
            }
            if r.action != RelabelAction::Replace && r.source_labels.is_empty() {
                err(format!("{rp}.source_labels"), "keep and drop need source_labels".into());
            }
        }
        if t.max_series.is_some_and(|n| !(1..=100_000).contains(&n)) {
            err(format!("{path}.max_series"), "must be between 1 and 100000".into());
        }
        if t.max_body_bytes.is_some_and(|n| !(1..=256 << 20).contains(&n)) {
            err(format!("{path}.max_body_bytes"), "must be between 1 byte and 256 MiB".into());
        }
    }
}

fn checks(c: &ChecksConfig, err: Err<'_>) {
    let base = "collectors.checks.checks";
    names(err, base, MAX_CHECKS, c.checks.iter().map(|t| t.name.as_str()));
    for (i, k) in c.checks.iter().enumerate() {
        let path = format!("{base}.{i}");
        timing(err, &path, k.interval, c.base.interval.unwrap_or(Dur::mins(1)), k.timeout);
        labels(err, &path, &k.labels);
        headers(err, &format!("{path}.headers"), &k.headers);
        if k.kind == CheckKind::Http {
            if !k.url.as_deref().is_some_and(http_url) {
                err(format!("{path}.url"), "an http check needs an http(s) URL".into());
            } else if k.url.as_deref().and_then(|u| u.split(['/', '?', '#']).nth(2)).is_some_and(|a| a.contains('@')) {
                err(format!("{path}.url"), "put credentials in headers (authorization), not in the URL".into());
            }
        } else if k.host.as_deref().is_none_or(|h| h.is_empty() || h.contains(['/', '\0', ' '])) {
            err(format!("{path}.host"), format!("a {} check needs a host name or address", k.kind.as_str()));
        }
        if k.kind == CheckKind::Tcp && k.port.is_none() {
            err(format!("{path}.port"), "a tcp check needs a port".into());
        }
        if k.port == Some(0) {
            err(format!("{path}.port"), "ports are 1 to 65535".into());
        }
        if k.method.as_deref().is_some_and(|m| m.is_empty() || !m.bytes().all(|b| b.is_ascii_alphabetic())) {
            err(format!("{path}.method"), "must be an HTTP method such as GET".into());
        }
        if let Some(Err(e)) = k.expect_status.as_deref().map(status_ranges) {
            err(format!("{path}.expect_status"), e);
        }
        for (key, v) in [("expect_body", &k.expect_body), ("expect", &k.expect)] {
            if let Some(Err(e)) = v.as_deref().map(Expect::parse) {
                err(format!("{path}.{key}"), e);
            }
        }
        if let Some(Err(e)) = k.server.as_deref().map(dns_server) {
            err(format!("{path}.server"), e);
        }
        if k.fail_after.is_some_and(|n| !(1..=100).contains(&n)) {
            err(format!("{path}.fail_after"), "must be between 1 and 100".into());
        }
        if k.count.is_some_and(|n| !(1..=20).contains(&n)) {
            err(format!("{path}.count"), "must be between 1 and 20".into());
        }
    }
}

/// `ip` or `ip:port` (port 53).
pub fn dns_server(s: &str) -> Result<std::net::SocketAddr, String> {
    s.parse()
        .or_else(|_| s.parse::<std::net::IpAddr>().map(|ip| (ip, 53).into()))
        .map_err(|_| format!("{s:?} is not an address such as 1.1.1.1 or 127.0.0.1:5353"))
}

fn logs(c: &LogsConfig, err: Err<'_>) {
    let base = "collectors.logs";
    names(err, &format!("{base}.files"), MAX_LOG_FILES, c.files.iter().map(|t| t.name.as_str()));
    if c.poll_interval.is_some_and(|d| !(Dur::ms(100)..=Dur::mins(1)).contains(&d)) {
        err(format!("{base}.poll_interval"), "must be between 100ms and 1m".into());
    }
    if c.rotate_wait.is_some_and(|d| !(Dur::secs(1)..=Dur::hours(1)).contains(&d)) {
        err(format!("{base}.rotate_wait"), "must be between 1s and 1h".into());
    }
    for (i, f) in c.files.iter().enumerate() {
        let path = format!("{base}.files.{i}");
        if f.paths.is_empty() {
            err(format!("{path}.paths"), "name at least one path".into());
        }
        for (j, p) in f.paths.iter().enumerate() {
            if let Err(e) = glob::Pattern::new(p) {
                err(format!("{path}.paths.{j}"), format!("bad glob: {e}"));
            } else if p.is_empty() {
                err(format!("{path}.paths.{j}"), "empty path".into());
            }
        }
        labels(err, &path, &f.labels);
        match (&f.regex, f.parse) {
            (None, LogParse::Regex) => err(format!("{path}.regex"), "parse: regex needs a pattern".into()),
            (Some(re), _) => regex(err, format!("{path}.regex"), re),
            _ => {}
        }
        for (key, list) in [("include", &f.include), ("exclude", &f.exclude)] {
            for (j, re) in list.iter().enumerate() {
                regex(err, format!("{path}.{key}.{j}"), re);
            }
        }
        if let Some(re) = f.severity_from.as_deref().and_then(slashed) {
            regex(err, format!("{path}.severity_from"), re);
        }
        if let Some(m) = &f.multiline {
            regex(err, format!("{path}.multiline.start_pattern"), &m.start_pattern);
            if m.max_lines.is_some_and(|n| !(1..=10_000).contains(&n)) {
                err(format!("{path}.multiline.max_lines"), "must be between 1 and 10000".into());
            }
            if m.timeout.is_some_and(|d| !(Dur::ms(100)..=Dur::mins(1)).contains(&d)) {
                err(format!("{path}.multiline.timeout"), "must be between 100ms and 1m".into());
            }
        }
        if f.max_line_bytes.is_some_and(|n| !(256..=1 << 20).contains(&n)) {
            err(format!("{path}.max_line_bytes"), "must be between 256 bytes and 1 MiB".into());
        }
        if f.rate_limit.is_some_and(|n| !(1..=1_000_000).contains(&n)) {
            err(format!("{path}.rate_limit"), "must be between 1 and 1000000".into());
        }
    }
    if let Some(j) = &c.journald {
        if j.priority_max.is_some_and(|p| p > 7) {
            err(format!("{base}.journald.priority_max"), "must be between 0 (emerg) and 7 (debug)".into());
        }
        for (i, m) in j.matches.iter().enumerate() {
            // a leading dash would be read as a journalctl option
            if m.starts_with('-') || !m.contains('=') {
                err(format!("{base}.journald.matches.{i}"), "must be FIELD=value".into());
            }
        }
    }
    if let Some(w) = &c.windows
        && (w.channels.is_empty() || w.channels.iter().any(|c| c.is_empty()))
    {
        err(format!("{base}.windows.channels"), "name at least one channel, such as System".into());
    }
}

/// Ket replaces `vault:<name>` when it delivers a config, so one that is still here has no value (or never will: in
/// krm.toml).
pub fn unresolved(c: &ServerConfig, err: Err<'_>) {
    fn walk(path: &str, v: &serde_json::Value, err: Err<'_>) {
        match v {
            serde_json::Value::String(s) if s.starts_with("vault:") => {
                let name = &s["vault:".len()..];
                err(
                    path.into(),
                    format!(
                        "the secret {name:?} has no value: set it for this environment in Ket (Settings, Secrets), then \
                         save the config again; in krm.toml write the value itself"
                    ),
                );
            }
            serde_json::Value::Array(a) => {
                a.iter().enumerate().for_each(|(i, v)| walk(&format!("{path}.{i}"), v, err));
            }
            serde_json::Value::Object(o) => o.iter().for_each(|(k, v)| walk(&format!("{path}.{k}"), v, err)),
            _ => {}
        }
    }
    if let Ok(serde_json::Value::Object(o)) = serde_json::to_value(c) {
        o.iter().for_each(|(k, v)| walk(k, v, err));
    }
}

/// Replaces the values that may be secrets, so a printed config never shows one.
pub fn mask(cfg: &mut ServerConfig) {
    fn hide(v: &mut String) {
        if !v.is_empty() && !v.starts_with("vault:") {
            *v = "***".into();
        }
    }
    cfg.transport.otlp.headers.values_mut().for_each(hide);
    let c = &mut cfg.collectors;
    c.exec.commands.iter_mut().flat_map(|x| x.env.values_mut()).for_each(hide);
    c.checks.checks.iter_mut().flat_map(|x| x.headers.values_mut()).for_each(hide);
    for a in c.scrape.targets.iter_mut().filter_map(|t| t.auth.as_mut()) {
        a.headers.values_mut().chain(a.password.as_mut()).chain(a.bearer.as_mut()).for_each(hide);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn cfg(v: serde_json::Value) -> ServerConfig {
        serde_json::from_value(json!({ "collectors": v })).unwrap()
    }

    #[test]
    fn collectors_run_once_they_have_items() {
        let on = |c: &ServerConfig, n: &str| c.resolve().iter().any(|r| r.name == n && r.enabled);
        let d = ServerConfig::default();
        assert!(CUSTOM.iter().all(|n| !on(&d, n)));
        let c = cfg(json!({
            "exec": {"commands": [{"name": "a", "command": ["true"]}]},
            "scrape": {"enabled": false, "targets": [{"name": "a", "url": "http://h/metrics"}]},
            "logs": {"journald": {}},
            "otlp_local": {"enabled": true}
        }));
        assert!(c.validate().is_empty(), "{:?}", c.validate());
        assert!(on(&c, "exec") && !on(&c, "scrape") && on(&c, "logs") && on(&c, "otlp_local"));
    }

    #[test]
    fn rules() {
        let c = cfg(json!({
            "exec": {"deadline": "1s", "metrics": {"krm.exec.up": {"interval": "5s"}}, "commands": [
                {"name": "a", "command": []},
                {"name": "a", "command": ["x"], "interval": "5s", "timeout": "6s", "parse": "json"},
                {"name": "b", "command": ["x"], "run_as": "root", "metric": "krm.exec.up", "env": {"A=B": "1"}},
                {"name": "c", "command": ["x"], "interval": "100ms", "labels": {"monitor": "x"},
                 "json_paths": {"m": "a.b"}}
            ]},
            "scrape": {"targets": [{"name": "s", "url": "ftp://x", "auth": {"username": "u"},
                "metric_relabel": [{"action": "replace"}, {"action": "keep", "regex": "("}]}]},
            "checks": {"checks": [
                {"name": "h", "kind": "http"},
                {"name": "t", "kind": "tcp", "host": "db", "expect_status": "2xx", "expect_body": "/(/"},
                {"name": "d", "kind": "dns", "host": "a.example", "server": "resolver"}
            ]},
            "logs": {"files": [{"name": "l", "paths": [], "parse": "regex", "include": ["("]}],
                "journald": {"priority_max": 9, "matches": ["--root=/"]}, "windows": {"channels": []}},
            "otlp_local": {"enabled": true, "http": "off", "grpc": "localhost"}
        }));
        let errs = c.validate().join("\n");
        for needle in [
            "exec.deadline",
            "exec.metrics.krm.exec.up.interval",
            "commands.0.command",
            "commands.1.name",
            "commands.1.timeout",
            "commands.1.json_paths",
            "commands.2.run_as",
            "commands.2.metric",
            "commands.2.env.A=B",
            "commands.3.interval",
            "commands.3.labels.monitor",
            "commands.3.json_paths.m",
            "targets.0.url",
            "targets.0.auth",
            "metric_relabel.0.target_label",
            "metric_relabel.1.regex",
            "metric_relabel.1.source_labels",
            "checks.0.url",
            "checks.1.port",
            "checks.1.expect_status",
            "checks.1.expect_body",
            "checks.2.server",
            "files.0.paths",
            "files.0.regex",
            "files.0.include.0",
            "journald.priority_max",
            "journald.matches.0",
            "windows.channels",
            "otlp_local.grpc",
        ] {
            assert!(errs.contains(needle), "missing {needle} in\n{errs}");
        }
    }

    #[test]
    fn printed_configs_hide_secrets() {
        let mut c = cfg(json!({
            "exec": {"commands": [{"name": "a", "command": ["x"], "env": {"P": "hunter2", "Q": "vault:q"}}]},
            "scrape": {"targets": [{"name": "s", "url": "http://x", "auth": {"bearer": "t0ken"}}]},
            "checks": {"checks": [{"name": "h", "kind": "http", "url": "http://x", "headers": {"x-key": "k3y"}}]}
        }));
        mask(&mut c);
        let s = serde_json::to_string(&c).unwrap();
        assert!(!s.contains("hunter2") && !s.contains("t0ken") && !s.contains("k3y") && s.contains("vault:q"), "{s}");
    }

    #[test]
    fn statuses() {
        assert_eq!(status_ranges("200-299, 418").unwrap(), vec![(200, 299), (418, 418)]);
        assert!(status_ranges("300-200").is_err() && status_ranges("").is_err());
    }
}
