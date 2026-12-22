//! From a line to an OTLP log record (26 §7.4): JSON, logfmt or a regex give fields; well-known field names become the
//! body, the severity, the time and the trace context, and the rest attributes.

use opentelemetry_proto::tonic::common::v1::{AnyValue, KeyValue, any_value};
use opentelemetry_proto::tonic::logs::v1::LogRecord;
use regex::Regex;
use serde_json::{Map, Value};

use crate::config::custom::{LogFile, LogParse, slashed};

const MESSAGE: &[&str] = &["message", "msg", "log", "event", "text"];
const LEVEL: &[&str] = &["level", "severity", "lvl", "loglevel", "log.level", "severity_text", "levelname"];
const TIME: &[&str] = &["time", "timestamp", "ts", "@timestamp", "datetime", "t"];
const TRACE: &[&str] = &["trace_id", "traceId", "trace.id", "traceID"];
const SPAN: &[&str] = &["span_id", "spanId", "span.id", "spanID"];
/// Attributes kept per record.
const MAX_ATTRIBUTES: usize = 128;

#[derive(Debug)]
pub struct Parser {
    parse: LogParse,
    regex: Option<Regex>,
    level_field: Option<String>,
    level_regex: Option<Regex>,
    include: Vec<Regex>,
    exclude: Vec<Regex>,
}

pub fn any(v: any_value::Value) -> Option<AnyValue> {
    Some(AnyValue { value: Some(v) })
}

pub fn attr(k: &str, v: any_value::Value) -> KeyValue {
    KeyValue { key: k.into(), value: any(v), ..Default::default() }
}

pub fn text(s: impl Into<String>) -> any_value::Value {
    any_value::Value::StringValue(s.into())
}

/// OTel severity number and the source's own text for it. Numbers are read as pino and bunyan levels (10 to 60).
pub fn severity(s: &str) -> Option<(i32, String)> {
    let n = match s.trim().to_ascii_lowercase().as_str() {
        "trace" | "trc" | "verbose" | "silly" | "10" => 1,
        "debug" | "dbg" | "d" | "20" => 5,
        "info" | "inf" | "information" | "informational" | "i" | "30" => 9,
        "notice" => 10,
        "warn" | "warning" | "wrn" | "w" | "40" => 13,
        "error" | "err" | "e" | "50" => 17,
        "critical" | "crit" => 18,
        "alert" => 19,
        "fatal" | "ftl" | "panic" | "emergency" | "emerg" | "f" | "60" => 21,
        _ => return None,
    };
    Some((n, s.trim().to_string()))
}

/// RFC 3339 (a space may stand for the `T`), or seconds, milliseconds, microseconds or nanoseconds since 1970. A time
/// without a zone is not guessed at.
pub fn time_nanos(v: &Value) -> Option<u64> {
    let n = match v {
        Value::Number(n) => n.as_f64()?,
        Value::String(s) => {
            let s = s.trim();
            if let Ok(n) = s.parse::<f64>() {
                n
            } else {
                let s = s.replacen(' ', "T", 1).replace(',', ".");
                let t = time::OffsetDateTime::parse(&s, &time::format_description::well_known::Rfc3339).ok()?;
                return u64::try_from(t.unix_timestamp_nanos()).ok();
            }
        }
        _ => return None,
    };
    let scale = match n {
        n if n < 1e8 => return None,
        n if n < 1e11 => 1_000_000_000,
        n if n < 1e14 => 1_000_000,
        n if n < 1e17 => 1_000,
        _ => 1,
    };
    // whole numbers stay exact
    Some(if n.fract() == 0.0 { n as u64 * scale } else { (n * scale as f64) as u64 })
}

pub fn hex<const N: usize>(s: &str) -> Option<Vec<u8>> {
    let s = s.trim().replace('-', "");
    (s.len() == 2 * N && s.is_ascii())
        .then(|| (0..N).map(|i| u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()).collect::<Option<Vec<u8>>>())
        .flatten()
        .filter(|b| b.iter().any(|b| *b != 0))
}

impl Parser {
    pub fn new(c: &LogFile) -> Result<Self, String> {
        let re = |s: &str| Regex::new(s).map_err(|e| format!("bad regex {s:?}: {e}"));
        let level = c.severity_from.as_deref();
        let level_regex = level.and_then(slashed).map(re).transpose()?;
        Ok(Self {
            parse: c.parse,
            regex: c.regex.as_deref().map(re).transpose()?,
            level_field: level.filter(|_| level_regex.is_none()).map(String::from),
            level_regex,
            include: c.include.iter().map(|s| re(s)).collect::<Result<_, _>>()?,
            exclude: c.exclude.iter().map(|s| re(s)).collect::<Result<_, _>>()?,
        })
    }

    /// Whether `include` and `exclude` keep the text.
    pub fn keeps(&self, s: &str) -> bool {
        (self.include.is_empty() || self.include.iter().any(|r| r.is_match(s)))
            && !self.exclude.iter().any(|r| r.is_match(s))
    }

    /// `now` is the time of a record that names none.
    pub fn record(&self, line: &str, now: u64) -> LogRecord {
        let mut r = LogRecord { time_unix_nano: now, observed_time_unix_nano: now, ..Default::default() };
        let mut fields = self.fields(line).unwrap_or_default();
        fn pick<'a>(fields: &mut Map<String, Value>, names: &[&'a str]) -> Option<(&'a str, Value)> {
            names.iter().find_map(|n| match fields.get(*n) {
                Some(Value::Null | Value::Object(_) | Value::Array(_)) | None => None,
                Some(_) => fields.remove(*n).map(|v| (*n, v)),
            })
        }
        let own: Vec<&str> = self.level_field.iter().map(String::as_str).collect();
        let level = pick(&mut fields, if own.is_empty() { LEVEL } else { &own });
        let time = pick(&mut fields, TIME);
        let (trace, span) = (pick(&mut fields, TRACE), pick(&mut fields, SPAN));
        let message = pick(&mut fields, MESSAGE);

        let mut found = level.as_ref().and_then(|(_, v)| severity(&plain(v)));
        if let Some(re) = &self.level_regex {
            let caps = re.captures(line);
            found = caps.and_then(|c| c.get(1).or(c.get(0)).and_then(|m| severity(m.as_str()))).or(found);
        }
        if let Some((n, t)) = found {
            r.severity_number = n;
            r.severity_text = t;
        }
        // fields that did not mean what their name says stay as attributes
        for (name, v) in [
            level.filter(|_| r.severity_number == 0),
            time.filter(|(_, v)| {
                let t = time_nanos(v);
                r.time_unix_nano = t.unwrap_or(now);
                t.is_none()
            }),
        ]
        .into_iter()
        .flatten()
        {
            fields.insert(name.into(), v);
        }
        for (id, n) in [(trace, 16), (span, 8)] {
            let Some((name, v)) = id else { continue };
            let s = plain(&v);
            match if n == 16 { hex::<16>(&s) } else { hex::<8>(&s) } {
                Some(b) if n == 16 => r.trace_id = b,
                Some(b) => r.span_id = b,
                None => {
                    fields.insert(name.into(), v);
                }
            }
        }
        r.body = any(text(message.map_or_else(|| line.to_string(), |(_, v)| plain(&v))));
        flatten("", fields, &mut r.attributes);
        r
    }

    fn fields(&self, line: &str) -> Option<Map<String, Value>> {
        match self.parse {
            LogParse::None => None,
            LogParse::Json => match serde_json::from_str(line.trim()) {
                Ok(Value::Object(m)) => Some(m),
                _ => None,
            },
            LogParse::Logfmt => logfmt(line),
            LogParse::Regex => {
                let re = self.regex.as_ref()?;
                let c = re.captures(line)?;
                let named = re.capture_names().flatten();
                Some(named.filter_map(|n| c.name(n).map(|m| (n.into(), m.as_str().into()))).collect())
            }
        }
    }
}

fn plain(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        v => v.to_string(),
    }
}

/// Nested objects become dotted keys; arrays stay JSON text.
fn flatten(prefix: &str, m: Map<String, Value>, out: &mut Vec<KeyValue>) {
    for (k, v) in m {
        if out.len() >= MAX_ATTRIBUTES {
            return;
        }
        let key = if prefix.is_empty() { k } else { format!("{prefix}.{k}") };
        let v = match v {
            Value::Null => continue,
            Value::Object(o) => {
                flatten(&key, o, out);
                continue;
            }
            Value::Bool(b) => any_value::Value::BoolValue(b),
            Value::Number(n) => match n.as_i64() {
                Some(i) => any_value::Value::IntValue(i),
                None => any_value::Value::DoubleValue(n.as_f64().unwrap_or_default()),
            },
            Value::String(s) => text(s),
            v => text(v.to_string()),
        };
        out.push(attr(&key, v));
    }
}

/// `key=value key="quoted value" flag`; `None` for a line without a single pair.
fn logfmt(line: &str) -> Option<Map<String, Value>> {
    let mut m = Map::new();
    let mut pairs = false;
    let mut rest = line.trim_start();
    while !rest.is_empty() {
        let end = rest.find(|c: char| c == '=' || c.is_whitespace()).unwrap_or(rest.len());
        let key = &rest[..end];
        rest = &rest[end..];
        let value = match rest.strip_prefix('=') {
            None => Value::Bool(true),
            Some(r) if r.starts_with('"') => {
                pairs = true;
                let mut out = String::new();
                let mut it = r[1..].char_indices();
                let mut end = r.len();
                while let Some((i, c)) = it.next() {
                    match c {
                        '"' => {
                            end = i + 2;
                            break;
                        }
                        '\\' => match it.next() {
                            Some((_, 'n')) => out.push('\n'),
                            Some((_, 't')) => out.push('\t'),
                            Some((_, c)) => out.push(c),
                            None => {}
                        },
                        c => out.push(c),
                    }
                }
                rest = &r[end..];
                out.into()
            }
            Some(r) => {
                pairs = true;
                let end = r.find(char::is_whitespace).unwrap_or(r.len());
                rest = &r[end..];
                r[..end].into()
            }
        };
        if !key.is_empty() {
            m.insert(key.into(), value);
        }
        rest = rest.trim_start();
    }
    pairs.then_some(m)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use serde_json::json;

    fn parser(v: Value) -> Parser {
        let mut o = json!({"name": "t", "paths": ["x"]});
        o.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
        Parser::new(&serde_json::from_value(o).unwrap()).unwrap()
    }

    fn body(r: &LogRecord) -> &str {
        match r.body.as_ref().and_then(|b| b.value.as_ref()) {
            Some(any_value::Value::StringValue(s)) => s,
            other => panic!("{other:?}"),
        }
    }

    fn get(r: &LogRecord, k: &str) -> Option<any_value::Value> {
        r.attributes.iter().find(|a| a.key == k).and_then(|a| a.value.clone()?.value)
    }

    #[test]
    fn json_lines() {
        let p = parser(json!({"parse": "json"}));
        let r = p.record(
            r#"{"level":40,"time":1760000000123,"msg":"slow","trace_id":"0af7651916cd43dd8448eb211c80319c","req":{"id":7,"ok":true},"tags":["a"]}"#,
            5,
        );
        assert_eq!((body(&r), r.severity_number, r.time_unix_nano), ("slow", 13, 1_760_000_000_123_000_000));
        assert_eq!((r.trace_id.len(), r.observed_time_unix_nano), (16, 5));
        assert_eq!(get(&r, "req.id"), Some(any_value::Value::IntValue(7)));
        assert_eq!(get(&r, "req.ok"), Some(any_value::Value::BoolValue(true)));
        assert_eq!(get(&r, "tags"), Some(text("[\"a\"]")));
        // fields that do not parse stay, and a line that is no JSON is its own body
        let r = p.record(r#"{"level":"loud","time":"yesterday","trace_id":"nope","event":"x"}"#, 5);
        assert_eq!((r.severity_number, r.time_unix_nano, body(&r)), (0, 5, "x"));
        assert_eq!(r.attributes.len(), 3);
        assert_eq!(body(&p.record("plain", 5)), "plain");
    }

    #[test]
    fn logfmt_and_regex_lines() {
        let p = parser(json!({"parse": "logfmt"}));
        let r = p.record(r#"ts=2026-01-02T03:04:05Z lvl=error msg="a \"b\" c" n=1 debug"#, 5);
        assert_eq!((body(&r), r.severity_number), ("a \"b\" c", 17));
        assert_eq!(r.time_unix_nano, 1_767_323_045_000_000_000);
        assert_eq!(get(&r, "n"), Some(text("1")));
        assert_eq!(body(&p.record("no pairs here", 5)), "no pairs here");

        let p = parser(json!({"parse": "regex", "regex": r"^(?P<time>\S+ \S+) \[(?P<sev>\w+)\] (?P<message>.*)$",
            "severity_from": "sev"}));
        let r = p.record("2026-01-02 03:04:05,500Z [warn] careful", 5);
        assert_eq!((body(&r), r.severity_number, r.time_unix_nano), ("careful", 13, 1_767_323_045_500_000_000));
        assert_eq!(r.severity_text, "warn");
    }

    #[test]
    fn severity_from_the_line_and_filters() {
        let p = parser(json!({"severity_from": "/^\\[(\\w+)\\]/", "include": ["pay"], "exclude": ["ping"]}));
        assert_eq!(p.record("[ERROR] pay failed", 5).severity_number, 17);
        assert!(p.keeps("pay 1") && !p.keeps("pay ping") && !p.keeps("other"));
    }

    #[test]
    fn times() {
        for (v, want) in [
            (json!(1_760_000_000), Some(1_760_000_000_000_000_000)),
            (json!("1760000000.5"), Some(1_760_000_000_500_000_000)),
            (json!("2026-01-02T03:04:05+01:00"), Some(1_767_319_445_000_000_000)),
            (json!("2026-01-02T03:04:05"), None),
            (json!(12), None),
        ] {
            assert_eq!(time_nanos(&v), want, "{v}");
        }
    }

    proptest! {
        #[test]
        fn never_panics(s in "\\PC{0,60}") {
            for p in ["json", "logfmt", "none"] {
                let _ = parser(json!({"parse": p})).record(&s, 0);
            }
        }
    }
}
