//! `krm.toml` `[overrides]` (26 §5.2 level 5): applied only to keys the server leaves at the built-in default and
//! only when the key is not locked. The agent reports what it applied and what it ignored.

use std::collections::BTreeMap;

use serde::Serialize;
use serde_json::{Map, Value};

use super::server::ServerConfig;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Ignored {
    pub key: String,
    /// `server_set`, `locked` or `invalid`.
    pub reason: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct OverridesReport {
    pub applied: Vec<String>,
    pub ignored: Vec<Ignored>,
}

/// Value at a dotted path (`collectors.disk.interval`); keys may themselves hold dots (metric names), so each step
/// takes the longest key present.
pub fn get_path<'a>(v: &'a Value, path: &str) -> Option<&'a Value> {
    if path.is_empty() {
        return Some(v);
    }
    let obj = v.as_object()?;
    let parts: Vec<&str> = path.split('.').collect();
    for n in (1..=parts.len()).rev() {
        let key = parts[..n].join(".");
        if let Some(child) = obj.get(&key)
            && let Some(found) = get_path(child, &parts[n..].join("."))
        {
            return Some(found);
        }
    }
    None
}

/// Sets a dotted path, creating objects. Keys known to the catalog with dots (metric names) are matched as one step
/// when they already exist; a new key with dots is split at the first dot unless `whole_tail` names it.
fn set_path(v: &mut Value, path: &str, new: Value) {
    if !v.is_object() {
        *v = Value::Object(Map::new());
    }
    let obj = v.as_object_mut().expect("object");
    let parts: Vec<&str> = path.split('.').collect();
    // reuse the longest existing key, or a metric name under `metrics`, as one step
    let step = (1..=parts.len())
        .rev()
        .find(|&n| obj.contains_key(&parts[..n].join(".")) || crate::semconv::metric(&parts[..n].join(".")).is_some())
        .unwrap_or(1);
    let key = parts[..step].join(".");
    if step == parts.len() {
        obj.insert(key, new);
    } else {
        let child = obj.entry(key).or_insert_with(|| Value::Object(Map::new()));
        set_path(child, &parts[step..].join("."), new);
    }
}

fn is_unset(v: Option<&Value>) -> bool {
    matches!(v, None | Some(Value::Null))
}

/// Applies `overrides` on top of `server` (the resolved server JSON). `defaults` is the built-in default config.
pub fn apply(server: &ServerConfig, overrides: &BTreeMap<String, Value>) -> (ServerConfig, OverridesReport) {
    let defaults = serde_json::to_value(ServerConfig::default()).expect("default config serializes");
    let mut merged = serde_json::to_value(server).expect("config serializes");
    let mut report = OverridesReport::default();
    for (key, value) in overrides {
        if server.lock.locks(key) {
            report.ignored.push(Ignored { key: key.clone(), reason: "locked", error: None });
            continue;
        }
        let current = get_path(&merged, key);
        let default = get_path(&defaults, key);
        if !is_unset(current) && current != default {
            report.ignored.push(Ignored { key: key.clone(), reason: "server_set", error: None });
            continue;
        }
        let mut candidate = merged.clone();
        set_path(&mut candidate, key, value.clone());
        let checked =
            serde_json::from_value::<ServerConfig>(candidate.clone()).map_err(|e| e.to_string()).and_then(|c| {
                let errs = c.validate();
                // the key must land somewhere the types know, or it would be dropped silently
                let lands = get_path(&serde_json::to_value(&c).unwrap_or_default(), key).is_some();
                if !errs.is_empty() {
                    Err(errs.join("; "))
                } else if !lands {
                    Err("unknown key".into())
                } else {
                    Ok(())
                }
            });
        match checked {
            Ok(()) => {
                merged = candidate;
                report.applied.push(key.clone());
            }
            Err(e) => report.ignored.push(Ignored { key: key.clone(), reason: "invalid", error: Some(e) }),
        }
    }
    let cfg = serde_json::from_value(merged).expect("every applied override was checked");
    (cfg, report)
}

/// Source of every leaf of the effective config: `default`, `server` (or `standalone`) and `override`.
pub fn sources(
    effective: &ServerConfig,
    base_label: &'static str,
    report: &OverridesReport,
) -> BTreeMap<String, &'static str> {
    let defaults = serde_json::to_value(ServerConfig::default()).expect("default config serializes");
    let eff = serde_json::to_value(effective).expect("config serializes");
    let mut out = BTreeMap::new();
    walk(&eff, "", &mut |path, v| {
        let src = if report.applied.iter().any(|k| path == k || path.starts_with(&format!("{k}."))) {
            "override"
        } else if get_path(&defaults, path) == Some(v) {
            "default"
        } else {
            base_label
        };
        out.insert(path.to_string(), src);
    });
    out
}

fn walk(v: &Value, prefix: &str, f: &mut dyn FnMut(&str, &Value)) {
    match v {
        Value::Object(m) if !m.is_empty() => {
            for (k, child) in m {
                let p = if prefix.is_empty() { k.clone() } else { format!("{prefix}.{k}") };
                walk(child, &p, f);
            }
        }
        _ => f(prefix, v),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::server::{Lock, LockMode};
    use proptest::prelude::*;
    use serde_json::json;

    fn ov(pairs: &[(&str, Value)]) -> BTreeMap<String, Value> {
        pairs.iter().map(|(k, v)| (k.to_string(), v.clone())).collect()
    }

    #[test]
    fn applies_where_the_server_leaves_the_default() {
        let server: ServerConfig = serde_json::from_value(json!({"flush_interval": "30s"})).unwrap();
        let (cfg, rep) = apply(
            &server,
            &ov(&[
                ("flush_interval", json!("5s")),
                ("max_series", json!(500)),
                ("collectors.disk.filters.mounts.include", json!(["/data*"])),
                ("collectors.cpu.metrics.system.cpu.utilization.interval", json!("5s")),
            ]),
        );
        assert_eq!(cfg.flush_interval.to_string(), "30s", "the server wins");
        assert_eq!(cfg.max_series, 500);
        assert_eq!(cfg.collectors.disk.filters["mounts"].include.as_deref(), Some(&["/data*".to_string()][..]));
        assert_eq!(
            cfg.collectors.cpu.metrics["system.cpu.utilization"].interval.map(|d| d.to_string()).as_deref(),
            Some("5s")
        );
        assert_eq!(rep.ignored, vec![Ignored { key: "flush_interval".into(), reason: "server_set", error: None }]);
        assert_eq!(rep.applied.len(), 3);

        let src = sources(&cfg, "server", &rep);
        assert_eq!(src["flush_interval"], "server");
        assert_eq!(src["max_series"], "override");
        assert_eq!(src["buffer.max_bytes"], "default");
    }

    #[test]
    fn locks_and_invalid_values() {
        let server = ServerConfig { lock: Lock::Keys(vec!["collectors.disk".into()]), ..Default::default() };
        let (cfg, rep) = apply(
            &server,
            &ov(&[
                ("collectors.disk.interval", json!("1m")),
                ("flush_interval", json!("1ms")),
                ("no.such.key", json!(1)),
                ("agent.worker_threads", json!(4)),
            ]),
        );
        let reasons: Vec<(&str, &str)> = rep.ignored.iter().map(|i| (i.key.as_str(), i.reason)).collect();
        assert!(reasons.contains(&("collectors.disk.interval", "locked")));
        assert!(reasons.contains(&("flush_interval", "invalid")));
        assert!(reasons.contains(&("no.such.key", "invalid")));
        assert_eq!(rep.applied, vec!["agent.worker_threads".to_string()]);
        assert_eq!(cfg.agent.worker_threads, 4);

        let all = ServerConfig { lock: Lock::Mode(LockMode::All), ..Default::default() };
        let (_, rep) = apply(&all, &ov(&[("max_series", json!(10))]));
        assert_eq!(rep.ignored[0].reason, "locked");
    }

    proptest! {
        // precedence: an override never changes a key the server set to a non-default value, always lands on a key
        // the server left at default (when valid), and never lands on a locked key
        #[test]
        fn precedence(server_sets in any::<bool>(), locked in any::<bool>(), srv in 1u32..50_000, local in 1u32..50_000) {
            let mut server = ServerConfig::default();
            let srv = if srv == 20_000 { 20_001 } else { srv };
            if server_sets { server.max_series = srv; }
            if locked { server.lock = Lock::Keys(vec!["max_series".into()]); }
            let (cfg, rep) = apply(&server, &ov(&[("max_series", json!(local))]));
            if locked {
                prop_assert_eq!(cfg.max_series, server.max_series);
                prop_assert_eq!(rep.ignored[0].reason, "locked");
            } else if server_sets {
                prop_assert_eq!(cfg.max_series, srv);
                prop_assert_eq!(rep.ignored[0].reason, "server_set");
            } else {
                prop_assert_eq!(cfg.max_series, local);
                prop_assert_eq!(rep.applied.len(), 1);
            }
        }
    }
}
