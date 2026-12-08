//! Committed artifacts stay equal to the code: `catalog.json`, `config.schema.json` and the series-hash goldens.
//! `KRM_BLESS=1 cargo test --test goldens` rewrites them after an intended change.

use std::collections::BTreeSet;
use std::path::Path;

use krm::config::ServerConfig;
use krm::config::server::schema;
use krm::semconv;
use krm::series::series_hash;
use serde_json::{Value, json};

fn golden(rel: &str, actual: &str) {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(rel);
    if std::env::var_os("KRM_BLESS").is_some() {
        std::fs::write(&path, actual).unwrap();
        return;
    }
    let want = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("{rel}: {e} (run KRM_BLESS=1 cargo test --test goldens)"))
        .replace("\r\n", "\n");
    assert!(want == actual, "{rel} is stale: run KRM_BLESS=1 cargo test --test goldens");
}

fn pretty(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap() + "\n"
}

#[test]
fn catalog_json_is_current() {
    golden("catalog.json", &pretty(&semconv::catalog_json()));
}

#[test]
fn config_schema_is_current() {
    golden("config.schema.json", &pretty(&schema()));
}

#[test]
fn series_hash_goldens() {
    let cases = [
        ("system.cpu.utilization", vec![]),
        ("system.cpu.utilization", vec![("state", "user"), ("monitor", "web-1"), ("host.name", "web-1.fra1")]),
        (
            "system.filesystem.usage",
            vec![("mountpoint", "/data"), ("device", "/dev/sdb1"), ("type", "xfs"), ("state", "used")],
        ),
        ("hw.temperature", vec![("sensor", "coretemp/Package id 0"), ("dc", "fra1 ü")]),
    ];
    let rows: Vec<Value> = cases
        .iter()
        .map(|(name, labels)| {
            let l: Vec<(String, String)> = labels.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
            json!({"name": name, "labels": labels.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>(),
                   "hash": format!("{:016x}", series_hash(name, &l))})
        })
        .collect();
    golden("tests/fixtures/series_hash.json", &pretty(&Value::Array(rows)));
}

/// A config that sets every field of every type once.
fn full_config() -> Value {
    json!({
        "collectors": {
            "cpu": {"enabled": true, "interval": "5s", "deadline": "500ms",
                "filters": {"cpus": {"include": ["0", "1"], "exclude": ["/[2-9]/"]}},
                "metrics": {"system.cpu.utilization": {"enabled": true, "interval": "1s", "aggregate": "window",
                    "window": "10s", "stats": ["avg", "min", "max", "p95", "last", "count"], "drop_labels": ["state"]}}},
            "memory": {"enabled": true}, "disk": {"interval": "30s"}, "network": {"enabled": true},
            "uptime": {"enabled": false}, "temperature": {"enabled": true}, "fds": {"enabled": true},
            "self": {"interval": "1m"}
        },
        "flush_interval": "10s",
        "max_batch_series": 2000,
        "max_batch_bytes": 1048576,
        "compression": "gzip",
        "labels": {"dc": "fra1"},
        "drop_labels": ["type"],
        "rename_labels": {"interface": "nic"},
        "retention": {"raw": "3d", "1m": "30d", "1h": "400d", "1d": "1825d",
            "metrics": {"system.cpu.utilization": {"raw": "1h", "1m": "7d", "1h": "30d", "1d": "365d"}}},
        "buffer": {"max_bytes": 536870912, "policy": "block", "segment_bytes": 8388608, "resend_rate": 4.0, "live_first": true},
        "transport": {"mode": "otlp", "timeout": "10s", "otlp": {"endpoint": "https://otel.example:4318",
            "protocol": "http/json", "headers": {"x-key": "vault:otel"}, "temporality": "delta", "aggregate_as": "gauges"}},
        "max_series": 20000,
        "agent": {"worker_threads": 2, "log_level": "debug", "clock": {"correct": false}},
        "lock": ["labels", "collectors.disk"]
    })
}

fn deref<'a>(root: &'a Value, node: &'a Value) -> (&'a Value, Option<String>) {
    if let Some(r) = node.get("$ref").and_then(Value::as_str) {
        let name = r.trim_start_matches("#/$defs/");
        return (&root["$defs"][name], Some(name.to_string()));
    }
    for key in ["anyOf", "oneOf", "allOf"] {
        if let Some(alts) = node.get(key).and_then(Value::as_array) {
            for a in alts {
                let (d, name) = deref(root, a);
                if d.get("properties").is_some() || d.get("additionalProperties").is_some() {
                    return (d, name);
                }
            }
        }
    }
    (node, None)
}

/// Walks `value` against `node`, recording `Def.property` pairs; fails on a key the schema does not know.
fn walk(root: &Value, node: &Value, def: &str, value: &Value, path: &str, seen: &mut BTreeSet<String>) {
    let (node, name) = deref(root, node);
    let def = name.as_deref().unwrap_or(def);
    match value {
        Value::Object(m) => {
            if let Some(props) = node.get("properties").and_then(Value::as_object) {
                for (k, v) in m {
                    let p = props.get(k).unwrap_or_else(|| panic!("{path}.{k}: not in the schema"));
                    seen.insert(format!("{def}.{k}"));
                    walk(root, p, def, v, &format!("{path}.{k}"), seen);
                }
            } else if let Some(ap) = node.get("additionalProperties").filter(|a| a.is_object()) {
                for (k, v) in m {
                    walk(root, ap, def, v, &format!("{path}.{k}"), seen);
                }
            } else {
                panic!("{path}: an object where the schema has none");
            }
        }
        Value::Array(items) => {
            if let Some(it) = node.get("items") {
                for v in items {
                    walk(root, it, def, v, path, seen);
                }
            }
        }
        _ => {}
    }
}

#[test]
fn schema_round_trips_against_the_types() {
    let full = full_config();
    let cfg: ServerConfig = serde_json::from_value(full.clone()).expect("the types accept every field");
    assert!(cfg.validate().is_empty(), "{:?}", cfg.validate());
    assert_eq!(serde_json::to_value(&cfg).unwrap(), full, "serialize(deserialize(x)) == x");

    let s = schema();
    let mut seen = BTreeSet::new();
    walk(&s, &s, "ServerConfig", &full, "", &mut seen);
    // every property the schema declares is one the sample sets, so the schema has nothing the types lack
    let mut declared = BTreeSet::new();
    for k in s["properties"].as_object().unwrap().keys() {
        declared.insert(format!("ServerConfig.{k}"));
    }
    for (def, body) in s["$defs"].as_object().unwrap() {
        for k in body.get("properties").and_then(Value::as_object).into_iter().flat_map(|p| p.keys()) {
            declared.insert(format!("{def}.{k}"));
        }
    }
    assert_eq!(declared, seen);

    // the defaults serialize to a document the schema accepts too
    let mut seen = BTreeSet::new();
    walk(&s, &s, "ServerConfig", &serde_json::to_value(ServerConfig::default()).unwrap(), "", &mut seen);
}
