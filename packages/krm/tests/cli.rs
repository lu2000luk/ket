//! The `krm` binary on the machine running the tests.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn krm(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_krm"))
        .args(args)
        .env_remove("KRM_NAME")
        .env_remove("KRM_ENDPOINT")
        .env_remove("KRM_TOKEN")
        .output()
        .unwrap()
}

fn stdout(o: &Output) -> String {
    String::from_utf8_lossy(&o.stdout).replace("\r\n", "\n")
}

fn temp_toml(name: &str, body: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("krm-cli-{}-{name}.toml", std::process::id()));
    std::fs::write(&p, body).unwrap();
    p
}

fn committed(rel: &str) -> String {
    std::fs::read_to_string(Path::new(env!("CARGO_MANIFEST_DIR")).join(rel)).unwrap().replace("\r\n", "\n")
}

#[test]
fn version_schema_and_catalog() {
    let o = krm(&["version"]);
    assert!(o.status.success());
    assert!(stdout(&o).starts_with(&format!("krm {} (protocol 1; ", env!("CARGO_PKG_VERSION"))));
    assert_eq!(stdout(&krm(&["config", "schema"])), committed("config.schema.json"));
    assert_eq!(stdout(&krm(&["catalog"])), committed("catalog.json"));
}

#[test]
fn validate_and_print() {
    let good =
        temp_toml("good", "name = \"edge-1\"\n[overrides]\nmax_series = 100\n[standalone]\nflush_interval = \"30s\"\n");
    let o = krm(&["config", "validate", good.to_str().unwrap()]);
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    assert_eq!(stdout(&o), "ok\n");

    let o = krm(&["--config", good.to_str().unwrap(), "config", "print", "--effective"]);
    assert!(o.status.success());
    let v: serde_json::Value = serde_json::from_str(&stdout(&o)).unwrap();
    assert_eq!(v["config"]["max_series"], 100);
    assert_eq!(v["sources"]["max_series"], "override");
    assert_eq!(v["sources"]["flush_interval"], "standalone");

    let bad = temp_toml(
        "bad",
        "name = \"Bad Name\"\nendpoint = \"http://ket.local\"\ntoken = \"ket_krm_0123456789abcdef\"\n",
    );
    let o = krm(&["config", "validate", bad.to_str().unwrap()]);
    assert_eq!(o.status.code(), Some(1));
    let err = String::from_utf8_lossy(&o.stderr);
    assert!(err.contains("name:") && err.contains("allow_insecure"), "{err}");

    let secret = temp_toml("secret", "name = \"n\"\nendpoint = \"https://k\"\ntoken = \"ket_krm_0123456789abcdef\"\n");
    let printed = stdout(&krm(&["--config", secret.to_str().unwrap(), "config", "print"]));
    assert!(printed.contains("ket_krm_…cdef") && !printed.contains("0123456789"), "{printed}");

    for p in [good, bad, secret] {
        let _ = std::fs::remove_file(p);
    }
}

#[test]
fn test_command_reads_this_machine() {
    let cfg = temp_toml("test", "name = \"cli-test\"\n");
    let o = krm(&["--config", cfg.to_str().unwrap(), "test", "--collector", "memory"]);
    assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    let out = stdout(&o);
    let first: serde_json::Value = serde_json::from_str(out.lines().next().unwrap()).unwrap();
    assert!(first["series"]["name"].as_str().unwrap().starts_with("system."), "{first}");
    assert!(out.contains("\"system.memory.limit\""));
    assert!(String::from_utf8_lossy(&o.stderr).contains("memory: ok"));

    let o = krm(&["--config", cfg.to_str().unwrap(), "test", "--collector", "nope"]);
    assert_eq!(o.status.code(), Some(1));
    let _ = std::fs::remove_file(cfg);
}
