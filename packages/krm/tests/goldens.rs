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
            "self": {"interval": "1m"},
            "runtimes": {"enabled": true, "interval": "15s", "deadline": "10s", "filters": {}, "metrics":
                {"jvm.memory.used": {"enabled": false}}, "detect": true, "detect_interval": "1m"}
        },
        "runtimes": [{
            "name": "api", "runtime": "beam", "method": "auto", "interval": "15s", "timeout": "5s", "service_name": "api",
            "match": {"exe": "beam.smp", "name": "beam*", "cmdline": "*api*", "user": "app", "pidfile": "/run/api.pid",
                "systemd_unit": "api", "container": "4f1c"},
            "endpoint": "https://127.0.0.1:4000/metrics",
            "auth": {"username": "krm", "password": "vault:api-metrics"},
            "headers": {"x-key": "vault:api-key"},
            "options": {"max_processes": 16, "allow_inspector_signal": false, "event_loop_delay": false,
                "py_spy_path": "/usr/bin/py-spy", "rbspy_path": "/usr/bin/rbspy", "sampler_interval": "1m",
                "dotnet_counters_path": "/usr/bin/dotnet-counters", "command_timeout": "30s", "node": "api@web-1",
                "cookie": "vault:beam-cookie", "epmd_port": 4369, "dist_port": 9100, "allow_scheduler_wall_time": true,
                "ets_top": 20, "status_path": "/status", "max_body_bytes": 33554432}
        }, {
            "name": "one", "runtime": "go", "pid": 12, "method": "expvar", "endpoint": "http://127.0.0.1:6060",
            "auth": {"bearer_token": "vault:go"}, "options": {"max_processes": 1, "allow_inspector_signal": true,
                "event_loop_delay": true, "sampler_interval": "2m", "command_timeout": "10s", "epmd_port": 4369,
                "allow_scheduler_wall_time": false, "ets_top": 0, "status_path": "/fpm", "max_body_bytes": 1024}
        }],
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
    // the runtimes collector has no filter dimension, so its sample is the empty map that is not written back
    let mut written = full.clone();
    written["collectors"]["runtimes"].as_object_mut().unwrap().remove("filters");
    assert_eq!(serde_json::to_value(&cfg).unwrap(), written, "serialize(deserialize(x)) == x");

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

/// A fixed batch: two series, a raw point, an aggregated point and a counter.
fn golden_batch() -> krm::proto::Batch {
    use std::sync::Arc;

    use krm::semconv::Kind;
    use krm::series::{Point, SeriesDef};
    let common = |extra: &[(&str, &str)]| {
        let mut l: Vec<(String, String)> = vec![
            ("monitor".into(), "web-1".into()),
            ("host.name".into(), "web-1.fra1".into()),
            ("dc".into(), "fra1".into()),
        ];
        l.extend(extra.iter().map(|(k, v)| (k.to_string(), v.to_string())));
        l
    };
    let mem = Arc::new(SeriesDef::new("system.memory.usage", Kind::Gauge, "By", common(&[("state", "used")])));
    let net = Arc::new(SeriesDef::new(
        "system.network.io",
        Kind::Counter,
        "By",
        common(&[("interface", "eth0"), ("direction", "receive")]),
    ));
    let mut agg = Point::raw(mem.clone(), 1_796_464_810_000, 512.5);
    (agg.min, agg.max, agg.p95, agg.count) = (Some(500.0), Some(530.0), Some(529.0), Some(10));
    let points = vec![Point::raw(mem, 1_796_464_800_000, 512.0), Point::raw(net, 1_796_464_800_000, 123_456.0), agg];
    let id = krm::proto::uuid_v7(1_796_464_810_123, 0x0123_4567_89ab_cdef_0123_4567_89ab_cdef);
    let mut b = krm::proto::build_batch(42, id, 1_796_464_810_123, "krv_01h455vb4pex5vsknk084sn03r", &points, 0);
    b.stats = Some(krm::proto::AgentStats { points_collected: 3, series_active: 2, ..Default::default() });
    b
}

fn hex(bytes: &[u8]) -> String {
    let mut s: String =
        bytes.chunks(32).map(|c| c.iter().map(|b| format!("{b:02x}")).collect::<String>() + "\n").collect();
    if s.is_empty() {
        s.push('\n');
    }
    s
}

/// The native batch encoding (26 §8.2) and the OTLP conversion (§8.3) of the same batch, pinned.
#[test]
fn transport_encoding_goldens() {
    use krm::config::server::OtlpConfig;
    use krm::transport::otlp::{Converter, NodeInfo};
    use prost::Message;

    let batch = golden_batch();
    let bytes = batch.encode_to_vec();
    // field tags of proto/krm.proto: batch_id = 1 (bytes, 16 long), seq = 2 (varint)
    assert_eq!(&bytes[..2], &[0x0a, 0x10]);
    assert_eq!(&bytes[18..20], &[0x10, 42]);
    golden("tests/fixtures/transport/batch.hex", &hex(&bytes));
    assert_eq!(krm::proto::decode(&bytes).unwrap(), batch);

    let node = NodeInfo {
        monitor: "web-1".into(),
        host_name: "web-1.fra1".into(),
        host_id: Some("5f1c0000aabbccdd".into()),
        labels: [("dc".to_string(), "fra1".to_string())].into(),
    };
    let (m, _) = Converter::new(&node, &OtlpConfig::default()).convert(&batch);
    let m = m.unwrap();
    let json = serde_json::to_value(&m).unwrap();
    // os.type and host.arch depend on the machine running the test
    let mut stable = json.clone();
    for a in stable["resourceMetrics"][0]["resource"]["attributes"].as_array_mut().unwrap() {
        if a["key"] == "os.type" || a["key"] == "host.arch" {
            a["value"] = json!({"stringValue": "<platform>"});
        }
    }
    stable["resourceMetrics"][0]["scopeMetrics"][0]["scope"]["version"] = json!("<version>");
    golden("tests/fixtures/transport/otlp_metrics.json", &pretty(&stable));
}

/// Every field of the hand-written prost messages is declared with the same tag in `proto/krm.proto`.
#[test]
fn proto_file_matches_the_messages() {
    let src = std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join("proto/krm.proto")).unwrap();
    let fields: &[(&str, &[(&str, u32)])] = &[
        (
            "Batch",
            &[
                ("batch_id", 1),
                ("seq", 2),
                ("sent_at_ms", 3),
                ("config_version", 4),
                ("defs", 5),
                ("points", 6),
                ("logs", 7),
                ("stats", 8),
                ("part", 9),
                ("parts", 10),
            ],
        ),
        ("Label", &[("key", 1), ("value", 2)]),
        ("SeriesDef", &[("ref", 1), ("name", 2), ("kind", 3), ("unit", 4), ("labels", 5), ("hash", 6)]),
        ("Point", &[("ref", 1), ("ts_ms", 2), ("value", 3), ("min", 4), ("max", 5), ("count", 6), ("p95", 7)]),
        (
            "AgentStats",
            &[
                ("points_collected", 1),
                ("series_active", 2),
                ("series_dropped", 3),
                ("buffer_bytes", 4),
                ("buffer_batches", 5),
                ("dropped_batches", 6),
                ("dropped_points", 7),
                ("send_errors", 8),
                ("resent_batches", 9),
            ],
        ),
    ];
    for (msg, fs) in fields {
        let start = src.find(&format!("message {msg} {{")).unwrap_or_else(|| panic!("message {msg}"));
        let body = &src[start..start + src[start..].find("\n}").unwrap()];
        let declared = body.lines().filter(|l| l.trim_end().ends_with(';') && l.contains(" = ")).count();
        assert_eq!(declared, fs.len(), "{msg}: field count");
        for (name, tag) in *fs {
            assert!(body.contains(&format!(" {name} = {tag};")), "{msg}.{name} = {tag}");
        }
    }
}
