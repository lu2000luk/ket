//! Output of Nagios plugins (Monitoring Plugins development guidelines, "Performance data"): the exit code is the state
//! and everything after `|` is `'label'=value[UOM];[warn];[crit];[min];[max]`.

use std::borrow::Cow;

use super::CustomSample;
use crate::semconv::Kind;

#[derive(Debug, Clone, PartialEq)]
pub struct Perf {
    pub label: String,
    pub value: f64,
    pub unit: &'static str,
    pub kind: Kind,
}

/// The status text (first line, before `|`) and the performance data of every line.
pub fn parse(out: &str) -> (String, Vec<Perf>) {
    let text = out.lines().next().unwrap_or("").split('|').next().unwrap_or("").trim().to_string();
    // long output has its own `|`; every line after it is performance data
    let mut perf = Vec::new();
    let mut lines = out.lines();
    if let Some((_, p)) = lines.next().and_then(|l| l.split_once('|')) {
        perfdata(p, &mut perf);
    }
    let mut in_perf = false;
    for l in lines {
        if in_perf {
            perfdata(l, &mut perf);
        } else if let Some((_, p)) = l.split_once('|') {
            in_perf = true;
            perfdata(p, &mut perf);
        }
    }
    (text, perf)
}

fn perfdata(mut s: &str, out: &mut Vec<Perf>) {
    loop {
        s = s.trim_start();
        if s.is_empty() {
            return;
        }
        let (label, rest) = if let Some(q) = s.strip_prefix('\'') {
            let mut label = String::new();
            let mut it = q.char_indices().peekable();
            let mut end = None;
            while let Some((i, c)) = it.next() {
                if c != '\'' {
                    label.push(c);
                } else if it.peek().is_some_and(|(_, n)| *n == '\'') {
                    it.next();
                    label.push('\'');
                } else {
                    end = Some(i + 1);
                    break;
                }
            }
            let Some(end) = end else { return };
            (label, &q[end..])
        } else {
            let end = s.find('=').unwrap_or(s.len());
            (s[..end].to_string(), &s[end..])
        };
        let Some(rest) = rest.strip_prefix('=') else { return };
        let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
        let value = rest[..end].split(';').next().unwrap_or("");
        s = &rest[end..];
        let split = value.find(|c: char| !(c.is_ascii_digit() || "+-.,".contains(c))).unwrap_or(value.len());
        // `U` means the plugin could not read the value
        let Ok(n) = value[..split].replace(',', ".").parse::<f64>() else { continue };
        let (factor, unit, kind) = match &value[split..] {
            "s" => (1.0, "s", Kind::Gauge),
            "ms" => (1e-3, "s", Kind::Gauge),
            "us" => (1e-6, "s", Kind::Gauge),
            "ns" => (1e-9, "s", Kind::Gauge),
            "%" => (0.01, "1", Kind::Gauge),
            "B" => (1.0, "By", Kind::Gauge),
            "KB" => (1024.0, "By", Kind::Gauge),
            "MB" => (1048576.0, "By", Kind::Gauge),
            "GB" => (1073741824.0, "By", Kind::Gauge),
            "TB" => (1099511627776.0, "By", Kind::Gauge),
            "c" => (1.0, "", Kind::Counter),
            _ => (1.0, "", Kind::Gauge),
        };
        out.push(Perf { label, value: n * factor, unit, kind });
    }
}

/// Performance data as `nagios.<label>` metrics; a label that is not a metric name also becomes the label `perfdata`.
pub fn samples(perf: Vec<Perf>) -> impl Iterator<Item = CustomSample> {
    perf.into_iter().map(|p| {
        let clean: String = p
            .label
            .trim()
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '.' { c } else { '_' })
            .take(100)
            .collect();
        let s = CustomSample {
            name: Cow::Owned(format!("nagios.{clean}")),
            kind: p.kind,
            unit: p.unit.into(),
            labels: Vec::new(),
            value: p.value,
        };
        if clean == p.label { s } else { s.label("perfdata", p.label) }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plugin_output() {
        // from the guidelines' example, with quoted labels, thresholds and long output
        let out = "DISK OK - free space: / 3326 MB (56%); | /=2643MB;5948;5958;0;5968\n\
                   / 15272 MB (77%);\n\
                   /boot 68 MB (69%); | '/boot dir'=68MB;88;93;0;98 time=250ms\n\
                   'it''s'=12.5%;80;90 total=42c bad=U";
        let (text, perf) = parse(out);
        assert_eq!(text, "DISK OK - free space: / 3326 MB (56%);");
        let got: Vec<(&str, f64, &str)> = perf.iter().map(|p| (p.label.as_str(), p.value, p.unit)).collect();
        assert_eq!(
            got,
            vec![
                ("/", 2643.0 * 1048576.0, "By"),
                ("/boot dir", 68.0 * 1048576.0, "By"),
                ("time", 0.25, "s"),
                ("it's", 0.125, "1"),
                ("total", 42.0, "")
            ]
        );
        assert_eq!(perf[4].kind, Kind::Counter);
        let s: Vec<CustomSample> = samples(perf).collect();
        assert_eq!(s[1].name, "nagios._boot_dir");
        assert_eq!(s[1].labels, vec![("perfdata".to_string(), "/boot dir".to_string())]);
        assert_eq!((s[2].name.as_ref(), s[2].labels.len()), ("nagios.time", 0));
        assert_eq!(parse("CRITICAL").1, vec![]);
    }
}
