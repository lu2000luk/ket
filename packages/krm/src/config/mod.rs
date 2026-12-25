//! Configuration (26 §5): the `krm.toml` bootstrap, the server config with its JSON Schema, and local overrides.

pub mod bootstrap;
pub mod custom;
pub mod dur;
pub mod overrides;
pub mod runtimes;
pub mod server;

pub use bootstrap::{Bootstrap, Endpoint};
pub use dur::Dur;
pub use overrides::OverridesReport;
pub use server::ServerConfig;

/// The config KRM runs with before (or without) Ket: `[standalone]` without an endpoint, the built-in defaults
/// otherwise (the server config replaces it once the agent API delivers one), with `[overrides]` applied.
pub fn local_effective(b: &Bootstrap) -> Result<(ServerConfig, OverridesReport, &'static str), String> {
    let (base, label) = match b.endpoint()? {
        Endpoint::Standalone => (b.standalone_config()?, "standalone"),
        _ => (ServerConfig::default(), "server"),
    };
    let errs = base.validate();
    if !errs.is_empty() {
        return Err(format!("{label} config:\n  {}", errs.join("\n  ")));
    }
    let (cfg, report) = overrides::apply(&base, &b.overrides);
    Ok((cfg, report, label))
}

/// Every error in a bootstrap, its `[standalone]` and its `[overrides]` (`krm config validate`).
pub fn validate_all(b: &Bootstrap) -> Vec<String> {
    let mut errs = b.validate();
    if b.endpoint().is_err() {
        return errs; // already reported; the effective config depends on the endpoint
    }
    match local_effective(b) {
        Err(e) => errs.push(e),
        Ok((_, report, _)) => {
            for i in report.ignored.iter().filter(|i| i.reason == "invalid") {
                errs.push(format!("overrides.{}: {}", i.key, i.error.as_deref().unwrap_or("invalid")));
            }
        }
    }
    errs
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standalone_with_overrides() {
        let b = Bootstrap::parse(
            r#"
name = "edge-1"
[overrides]
"max_series" = 100
"flush_interval" = "20s"
"bogus" = 1
[standalone]
flush_interval = "30s"
"#,
        )
        .unwrap();
        let (cfg, report, label) = local_effective(&b).unwrap();
        assert_eq!(label, "standalone");
        assert_eq!(cfg.max_series, 100);
        assert_eq!(cfg.flush_interval, Dur::secs(30));
        assert_eq!(report.applied, vec!["max_series".to_string()]);
        let errs = validate_all(&b);
        assert_eq!(errs, vec!["overrides.bogus: unknown key".to_string()]);
    }

    #[test]
    fn invalid_standalone_is_reported() {
        let b = Bootstrap::parse("name = \"x\"\n[standalone]\nflush_interval = \"1h\"\n").unwrap();
        assert!(validate_all(&b).iter().any(|e| e.contains("flush_interval")));
        let b = Bootstrap::parse("name = \"x\"\n[standalone]\nflush_interval = \"soon\"\n").unwrap();
        assert!(validate_all(&b).iter().any(|e| e.starts_with("standalone:")));
    }
}
