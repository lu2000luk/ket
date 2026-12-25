//! Parser of the Prometheus text format 0.0.4 and OpenMetrics 1.0 text. Exposition timestamps and exemplars are read
//! over: a sample gets the time of the scrape. [`parse`] is for scrapes, whose text must be right; [`lines`] reads what it
//! can of a runtime's exporter.

use std::collections::HashMap;

use super::CustomSample;
use crate::semconv::Kind;

/// One sample line.
#[derive(Debug, Clone, PartialEq)]
pub struct Line {
    pub name: String,
    pub labels: Vec<(String, String)>,
    pub value: f64,
}

impl Line {
    pub fn label(&self, key: &str) -> Option<&str> {
        self.labels.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }
}

/// One line at a time: an endpoint may answer with millions, and few of them are kept. A line that does not parse is
/// skipped.
pub fn lines(text: &str) -> impl Iterator<Item = Line> {
    let word = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == ':';
    text.lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .filter_map(|l| sample(l).ok())
        .filter(move |l| l.name.chars().all(word))
}

fn sample(line: &str) -> Result<Line, String> {
    let (name, labels, rest) = series(line)?;
    let value = rest.split_whitespace().next().ok_or("no value")?;
    let value = number(value).ok_or("the value is not a number")?;
    Ok(Line { name, labels, value })
}

#[derive(Debug, Default)]
struct Family {
    kind: String,
    unit: Option<String>,
}

/// The samples of the text that `keep` (which may change them) lets through, at most `max` of them; the second value
/// counts the rest, which never take memory. An error names its line.
pub fn parse(
    text: &str,
    max: usize,
    keep: impl Fn(&mut CustomSample) -> bool,
) -> Result<(Vec<CustomSample>, usize), String> {
    let mut families: HashMap<&str, Family> = HashMap::new();
    let mut out = Vec::new();
    let mut cut = 0;
    for (i, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if let Some(c) = line.strip_prefix('#') {
            let mut w = c.trim_start().splitn(3, [' ', '\t']);
            match (w.next(), w.next(), w.next()) {
                (Some("TYPE"), Some(name), Some(t)) => families.entry(name).or_default().kind = t.trim().to_lowercase(),
                (Some("UNIT"), Some(name), Some(u)) => families.entry(name).or_default().unit = Some(u.trim().into()),
                (Some("EOF"), None, None) => break,
                _ => {}
            }
            continue;
        }
        let Line { name, labels, value } = sample(line).map_err(|e| at(i, line, &e))?;
        let Some((kind, unit)) = describe(&name, &families) else { continue };
        let mut s = CustomSample { name: name.into(), kind, unit: unit.into(), labels, value };
        if !keep(&mut s) {
            continue;
        }
        if out.len() >= max {
            cut += 1;
            continue;
        }
        out.push(s);
    }
    Ok((out, cut))
}

fn at(i: usize, line: &str, why: &str) -> String {
    format!("line {}: {why}: {:?}", i + 1, super::clip(line, 80))
}

fn number(s: &str) -> Option<f64> {
    match s {
        "+Inf" | "Inf" => Some(f64::INFINITY),
        "-Inf" => Some(f64::NEG_INFINITY),
        "NaN" => Some(f64::NAN),
        _ => s.parse().ok(),
    }
}

/// Kind and UCUM unit of a sample, `None` for `_created` timestamps.
fn describe(name: &str, families: &HashMap<&str, Family>) -> Option<(Kind, String)> {
    let mut found = families.get(name).filter(|f| !f.kind.is_empty()).map(|f| (name, "", f));
    for suffix in ["_total", "_bucket", "_sum", "_count", "_created", "_gsum", "_gcount", "_info"] {
        if found.is_none()
            && let Some(base) = name.strip_suffix(suffix)
            && let Some(f) = families.get(base).filter(|f| !f.kind.is_empty())
        {
            found = Some((base, suffix, f));
        }
    }
    let (base, suffix, family) = match found {
        Some((b, s, f)) => (b, s, Some(f)),
        None => (name, "", None),
    };
    if suffix == "_created" {
        return None;
    }
    let kind = match (family.map(|f| f.kind.as_str()), suffix) {
        (Some("counter"), _) => Kind::Counter,
        (Some("histogram"), "_bucket" | "_sum" | "_count") => Kind::Counter,
        (Some("summary"), "_sum" | "_count") => Kind::Counter,
        (Some(k), _) if k != "untyped" && k != "unknown" => Kind::Gauge,
        _ if name.ends_with("_total") => Kind::Counter,
        _ => Kind::Gauge,
    };
    let counts = ["_bucket", "_count", "_gcount", "_info"].contains(&suffix);
    let unit = match family.and_then(|f| f.unit.as_deref()) {
        _ if counts => "",
        Some(u) => u,
        None => base.strip_suffix("_total").unwrap_or(base).rsplit('_').next().unwrap_or(""),
    };
    let unit = match unit {
        "seconds" => "s",
        "milliseconds" => "ms",
        "bytes" => "By",
        "celsius" => "Cel",
        "hertz" => "Hz",
        "ratio" if kind == Kind::Gauge => "1",
        "percent" => "%",
        "volts" => "V",
        "amperes" => "A",
        "watts" => "W",
        "joules" => "J",
        "meters" => "m",
        "grams" => "g",
        _ => "",
    };
    Some((kind, unit.to_string()))
}

type Series<'a> = (String, Vec<(String, String)>, &'a str);

/// `name{a="b"} rest`, or the UTF-8 form `{"name", a="b"} rest`.
fn series(line: &str) -> Result<Series<'_>, String> {
    let end = line.find(|c: char| c == '{' || c.is_whitespace()).ok_or("no value")?;
    let mut name = line[..end].to_string();
    let rest = line[end..].trim_start();
    let mut labels = Vec::new();
    let Some(mut r) = rest.strip_prefix('{') else {
        return if name.is_empty() { Err("no metric name".into()) } else { Ok((name, labels, rest)) };
    };
    loop {
        r = r.trim_start_matches([' ', '\t', ',']);
        if let Some(rest) = r.strip_prefix('}') {
            return if name.is_empty() { Err("no metric name".into()) } else { Ok((name, labels, rest)) };
        }
        let key = if r.starts_with('"') {
            let (k, rest) = quoted(r)?;
            r = rest.trim_start();
            if !r.starts_with('=') {
                name = k;
                continue;
            }
            k
        } else {
            let end = r.find('=').ok_or("a label without a value")?;
            let k = r[..end].trim().to_string();
            r = &r[end..];
            k
        };
        if key.is_empty() {
            return Err("a label without a name".into());
        }
        let (v, rest) = quoted(r[1..].trim_start())?;
        labels.push((key, v));
        r = rest;
    }
}

fn quoted(s: &str) -> Result<(String, &str), String> {
    let s = s.strip_prefix('"').ok_or("a label value without quotes")?;
    let mut out = String::new();
    let mut it = s.char_indices();
    while let Some((i, c)) = it.next() {
        match c {
            '"' => return Ok((out, &s[i + 1..])),
            '\\' => match it.next().map(|(_, c)| c) {
                Some('n') => out.push('\n'),
                Some(c @ ('"' | '\\')) => out.push(c),
                Some(c) => out.extend(['\\', c]),
                None => break,
            },
            c => out.push(c),
        }
    }
    Err("a quote is not closed".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    fn find<'a>(s: &'a [CustomSample], name: &str) -> &'a CustomSample {
        s.iter().find(|s| s.name == name).unwrap_or_else(|| panic!("no {name}"))
    }

    #[test]
    fn prometheus_text() {
        let text = r#"
# HELP http_requests_total The total number of HTTP requests.
# TYPE http_requests_total counter
http_requests_total{method="post",code="200"} 1027 1395066363000
http_requests_total{method="post",code="400"}    3 1395066363000
msdos_file_access_time_seconds{path="C:\\DIR\\FILE.TXT",error="Cannot find file:\n\"FILE.TXT\""} 1.458255915e9
metric_without_timestamp_and_labels 12.47
something_weird{problem="division by zero"} +Inf -3982045
# TYPE http_request_duration_seconds histogram
http_request_duration_seconds_bucket{le="0.05"} 24054
http_request_duration_seconds_bucket{le="+Inf"} 144320
http_request_duration_seconds_sum 53423
http_request_duration_seconds_count 144320
# TYPE rpc_duration_seconds summary
rpc_duration_seconds{quantile="0.01"} 3102
rpc_duration_seconds_count 2693
"#;
        let (s, cut) = parse(text, 100, |_| true).unwrap();
        assert_eq!((s.len(), cut), (11, 0));
        let r = find(&s, "http_requests_total");
        assert_eq!((r.kind, r.value, r.unit.as_ref()), (Kind::Counter, 1027.0, ""));
        assert_eq!(r.labels, vec![("method".into(), "post".into()), ("code".into(), "200".into())]);
        let e = find(&s, "msdos_file_access_time_seconds");
        assert_eq!(e.labels[0].1, "C:\\DIR\\FILE.TXT");
        assert_eq!(e.labels[1].1, "Cannot find file:\n\"FILE.TXT\"");
        assert_eq!((e.kind, e.unit.as_ref()), (Kind::Gauge, "s"));
        assert_eq!(find(&s, "something_weird").value, f64::INFINITY);
        assert_eq!(find(&s, "http_request_duration_seconds_bucket").kind, Kind::Counter);
        let sum = find(&s, "http_request_duration_seconds_sum");
        assert_eq!((sum.kind, sum.unit.as_ref()), (Kind::Counter, "s"));
        assert_eq!(find(&s, "rpc_duration_seconds").kind, Kind::Gauge);
        assert_eq!(find(&s, "rpc_duration_seconds_count").kind, Kind::Counter);
        assert_eq!(parse(text, 4, |_| true).unwrap().1, 7);
        let (s, cut) = parse(text, 1, |s| s.name.starts_with("rpc_")).unwrap();
        assert_eq!((s.len(), cut), (1, 1), "what keep drops is not counted");
    }

    #[test]
    fn openmetrics_text() {
        let text = "# TYPE foo_seconds counter\n# UNIT foo_seconds seconds\n\
            foo_seconds_total{a=\"b\"} 17.0 1520879607.789 # {trace_id=\"KOO5\"} 0.67\n\
            foo_seconds_created 1520430000.123\n\
            # TYPE build info\nbuild_info{version=\"1.2\"} 1\n\
            {\"my.metric\", \"host.id\"=\"x\"} 2\n# EOF\nafter 1\n";
        let (s, _) = parse(text, 100, |_| true).unwrap();
        let names: Vec<&str> = s.iter().map(|s| s.name.as_ref()).collect();
        assert_eq!(names, ["foo_seconds_total", "build_info", "my.metric"]);
        assert_eq!((s[0].kind, s[0].unit.as_ref(), s[0].value), (Kind::Counter, "s", 17.0));
        assert_eq!(s[1].kind, Kind::Gauge);
        assert_eq!(s[2].labels, vec![("host.id".to_string(), "x".to_string())]);
    }

    #[test]
    fn errors_name_the_line() {
        for (text, needle) in [
            ("a 1\nb{x=\"1} 2", "line 2"),
            ("<html>", "line 1"),
            ("a{x=1} 2", "quotes"),
            ("a x", "not a number"),
            ("{a=\"b\"} 1", "no metric name"),
        ] {
            assert!(parse(text, 10, |_| true).unwrap_err().contains(needle), "{text}");
        }
    }

    #[test]
    fn lines_with_everything_the_formats_allow() {
        let got: Vec<Line> = lines(
            "# HELP a b\n# TYPE a gauge\na 1\nb{} 2 1700000000\n\
             c{x=\"1\",y=\"a \\\"q\\\" \\\\ {b}, c=d\\n\",} 3e3\n\
             d_bucket{le=\"+Inf\"} 5 # {trace_id=\"x\"} 0.67 1.5\ne NaN\nf{x=\"open\ng{x} 1\nbad-name 1\nh +Inf\n# EOF\n",
        )
        .collect();
        let show = |l: &Line| (l.name.clone(), l.labels.clone(), l.value);
        let s = |k: &str, v: &str| (k.to_string(), v.to_string());
        assert_eq!(show(&got[0]), ("a".into(), vec![], 1.0));
        assert_eq!(show(&got[1]), ("b".into(), vec![], 2.0));
        assert_eq!(show(&got[2]), ("c".into(), vec![s("x", "1"), s("y", "a \"q\" \\ {b}, c=d\n")], 3000.0));
        assert_eq!(show(&got[3]), ("d_bucket".into(), vec![s("le", "+Inf")], 5.0));
        assert!(got[4].value.is_nan());
        assert_eq!(show(&got[5]), ("h".into(), vec![], f64::INFINITY));
        assert_eq!(got.len(), 6);
    }

    proptest! {
        #[test]
        fn never_panics(s in "\\PC{0,80}") {
            let _ = parse(&s, 10, |_| true);
        }

        #[test]
        fn label_values_round_trip(v in "\\PC{0,30}") {
            let esc = v.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', "\\n");
            let (s, _) = parse(&format!("m{{l=\"{esc}\"}} 1"), 1, |_| true).unwrap();
            prop_assert_eq!(&s[0].labels[0].1, &v);
        }
    }
}
