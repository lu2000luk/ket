//! The subset of JSONPath the config uses to find numbers: `$`, `.key`, `['key']`, `[0]` and `[*]`.

use serde_json::Value;

#[derive(Debug, Clone, PartialEq)]
pub enum Step {
    Key(String),
    Index(usize),
    /// Every element of an array or every value of an object.
    All,
}

pub fn parse(path: &str) -> Result<Vec<Step>, String> {
    let bad = |why: &str| {
        format!("bad path {path:?}: {why}; write for example $.queues[0].depth, $['a b'] or $.disks[*].free")
    };
    let mut rest = path.strip_prefix('$').ok_or_else(|| bad("it starts with $"))?;
    let mut steps = Vec::new();
    while !rest.is_empty() {
        if let Some(r) = rest.strip_prefix('.') {
            let end = r.find(['.', '[']).unwrap_or(r.len());
            if end == 0 {
                return Err(bad("a dot needs a key after it"));
            }
            steps.push(if &r[..end] == "*" { Step::All } else { Step::Key(r[..end].to_string()) });
            rest = &r[end..];
        } else if let Some(r) = rest.strip_prefix('[') {
            if let Some(q) = r.chars().next().filter(|c| ['\'', '"'].contains(c)) {
                let end = r[1..].find(q).ok_or_else(|| bad("a quote is not closed"))? + 1;
                steps.push(Step::Key(r[1..end].to_string()));
                rest = r[end + 1..].strip_prefix(']').ok_or_else(|| bad("a bracket is not closed"))?;
            } else {
                let end = r.find(']').ok_or_else(|| bad("a bracket is not closed"))?;
                steps.push(match &r[..end] {
                    "*" => Step::All,
                    n => Step::Index(n.parse().map_err(|_| bad("brackets hold a number, * or a quoted key"))?),
                });
                rest = &r[end + 1..];
            }
        } else {
            return Err(bad("expected . or ["));
        }
    }
    Ok(steps)
}

/// The numbers at `steps`, each with the index (or key) of every `[*]` on its way, joined with `.`. Booleans are 1 and
/// 0; numeric strings count.
pub fn select(root: &Value, steps: &[Step]) -> Result<Vec<(Option<String>, f64)>, String> {
    let mut nodes: Vec<(Option<String>, &Value)> = vec![(None, root)];
    let mut wild = false;
    for step in steps {
        let mut next = Vec::new();
        for (at, v) in nodes {
            match step {
                Step::Key(k) => next.extend(v.get(k).map(|v| (at, v))),
                Step::Index(i) => next.extend(v.get(i).map(|v| (at, v))),
                Step::All => {
                    wild = true;
                    let name = |i: String| Some(at.as_ref().map_or(i.clone(), |a| format!("{a}.{i}")));
                    match v {
                        Value::Array(a) => next.extend(a.iter().enumerate().map(|(i, v)| (name(i.to_string()), v))),
                        Value::Object(o) => next.extend(o.iter().map(|(k, v)| (name(k.clone()), v))),
                        _ => {}
                    }
                }
            }
        }
        nodes = next;
    }
    if nodes.is_empty() && !wild {
        return Err("nothing there".into());
    }
    nodes
        .into_iter()
        // an element without a value (null) has no point
        .filter(|(_, v)| !(wild && v.is_null()))
        .map(|(at, v)| {
            let n = match v {
                Value::Number(n) => n.as_f64(),
                Value::Bool(b) => Some(f64::from(u8::from(*b))),
                Value::String(s) => s.trim().parse().ok(),
                _ => None,
            };
            n.map(|n| (at, n)).ok_or_else(|| format!("{} is not a number", super::clip(&v.to_string(), 60)))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn get(v: &Value, p: &str) -> Result<Vec<(Option<String>, f64)>, String> {
        select(v, &parse(p)?)
    }

    #[test]
    fn paths() {
        let v =
            json!({"a": {"b": 1.5, "c d": "7"}, "list": [{"n": 1}, {"n": true}, {"n": null}], "m": {"x": 2, "y": 3}});
        assert_eq!(get(&v, "$.a.b").unwrap(), vec![(None, 1.5)]);
        assert_eq!(get(&v, "$.a['c d']").unwrap(), vec![(None, 7.0)]);
        assert_eq!(get(&v, "$.list[0].n").unwrap(), vec![(None, 1.0)]);
        assert_eq!(get(&v, "$.list[*].n").unwrap(), vec![(Some("0".into()), 1.0), (Some("1".into()), 1.0)]);
        assert_eq!(get(&v, "$.m[*]").unwrap(), vec![(Some("x".into()), 2.0), (Some("y".into()), 3.0)]);
        assert_eq!(get(&json!(4), "$").unwrap(), vec![(None, 4.0)]);
        assert!(get(&v, "$.nope").is_err());
        assert!(get(&v, "$.a").unwrap_err().contains("not a number"));
        for bad in ["a.b", "$a", "$.", "$.a[", "$[x]", "$['a]", "$..a"] {
            assert!(parse(bad).is_err(), "{bad}");
        }
    }
}
