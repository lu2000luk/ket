//! The Prometheus and OpenMetrics text formats, as much of them as reading an exporter needs: sample lines with
//! escaped label values, timestamps and exemplars. A line that does not parse is skipped.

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

pub const ACCEPT: &str = "text/plain;version=0.0.4, application/openmetrics-text;version=1.0.0;q=0.5, */*;q=0.1";

/// One line at a time: an endpoint may answer with millions, and few of them are kept.
pub fn parse(text: &str) -> impl Iterator<Item = Line> {
    text.lines().filter_map(line)
}

fn line(l: &str) -> Option<Line> {
    let l = l.trim();
    if l.is_empty() || l.starts_with('#') {
        return None;
    }
    let end = l.find(|c: char| c == '{' || c.is_whitespace())?;
    let (name, mut rest) = l.split_at(end);
    let word = |c: char| c.is_ascii_alphanumeric() || c == '_' || c == ':';
    if name.is_empty() || !name.chars().all(word) {
        return None;
    }
    let mut labels = Vec::new();
    if let Some(r) = rest.strip_prefix('{') {
        rest = r.trim_start();
        while !rest.starts_with('}') {
            let (key, r) = rest.split_once('=')?;
            let (value, r) = quoted(r.trim_start())?;
            labels.push((key.trim().to_string(), value));
            rest = r.trim_start();
            rest = rest.strip_prefix(',').unwrap_or(rest).trim_start();
        }
        rest = &rest[1..];
    }
    // the value, then maybe a timestamp and an exemplar
    let value = match rest.split_whitespace().next()? {
        "+Inf" => f64::INFINITY,
        "-Inf" => f64::NEG_INFINITY,
        v => v.parse().ok()?,
    };
    Some(Line { name: name.to_string(), labels, value })
}

/// A quoted string with `\\`, `\"` and `\n`, and what follows it.
fn quoted(s: &str) -> Option<(String, &str)> {
    let mut out = String::new();
    let mut chars = s.strip_prefix('"')?.char_indices();
    while let Some((i, c)) = chars.next() {
        match c {
            '"' => return Some((out, &s[i + 2..])),
            '\\' => match chars.next()?.1 {
                'n' => out.push('\n'),
                c => out.push(c),
            },
            c => out.push(c),
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_with_everything_the_formats_allow() {
        let got: Vec<Line> = parse(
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
}
