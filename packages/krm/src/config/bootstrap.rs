//! `krm.toml`: the bootstrap (26 §5.1). Name, endpoint and token, a few local paths, `[overrides]` and
//! `[standalone]`. Every key also reads from `KRM_<KEY>` (env wins over the file), so a container install needs no
//! file.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::server::ServerConfig;

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Bootstrap {
    /// Monitor name, unique per env: `[a-z0-9][a-z0-9._-]{0,62}`. Defaults to the host name.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// `https://…` (Ket base URL), `unix:///path/krm.sock`, `pipe://name`; unset = standalone.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub endpoint: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token_file: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ca_file: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub buffer_dir: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub proxy: Option<String>,
    /// Read `/proc`, `/sys` and `/` under this prefix (container installs).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_root: Option<PathBuf>,
    /// Allow a plain `http://` endpoint.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub allow_insecure: bool,
    /// Local values by dotted key path, applied only where the server sets nothing and the key is not locked.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub overrides: BTreeMap<String, serde_json::Value>,
    /// The whole server-config shape, used only when no endpoint is set.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub standalone: Option<serde_json::Value>,
}

/// Where the endpoint points.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Endpoint {
    Http(String),
    Unix(PathBuf),
    Pipe(String),
    /// No Ket: `[standalone]` is the config.
    Standalone,
}

/// `KRM_*` variables read over the file.
const ENV_KEYS: &[&str] =
    &["name", "endpoint", "token", "token_file", "ca_file", "buffer_dir", "proxy", "host_root", "allow_insecure"];

/// Default `krm.toml` location for this OS (26 §5.1).
pub fn default_path() -> PathBuf {
    if cfg!(windows) {
        let base =
            std::env::var_os("ProgramData").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
        base.join("krm").join("krm.toml")
    } else if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/krm/krm.toml")
    } else if cfg!(target_os = "freebsd") {
        PathBuf::from("/usr/local/etc/krm/krm.toml")
    } else {
        PathBuf::from("/etc/krm/krm.toml")
    }
}

impl Bootstrap {
    pub fn parse(toml_src: &str) -> Result<Self, String> {
        toml::from_str(toml_src).map_err(|e| format!("krm.toml: {e}"))
    }

    /// Loads `path` (or the default path), then applies `KRM_*` from `env`. A missing file is fine only when no path
    /// was given explicitly.
    pub fn load(path: Option<&Path>, env: &dyn Fn(&str) -> Option<String>) -> Result<Self, String> {
        let file = path.map(Path::to_path_buf).unwrap_or_else(default_path);
        let mut b = match std::fs::read_to_string(&file) {
            Ok(src) => Self::parse(&src)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound && path.is_none() => Self::default(),
            Err(e) => return Err(format!("{}: {e}", file.display())),
        };
        b.apply_env(env)?;
        Ok(b)
    }

    pub fn apply_env(&mut self, env: &dyn Fn(&str) -> Option<String>) -> Result<(), String> {
        for key in ENV_KEYS {
            let var = format!("KRM_{}", key.to_ascii_uppercase());
            let Some(v) = env(&var).filter(|v| !v.is_empty()) else { continue };
            match *key {
                "name" => self.name = Some(v),
                "endpoint" => self.endpoint = Some(v),
                "token" => self.token = Some(v),
                "token_file" => self.token_file = Some(v.into()),
                "ca_file" => self.ca_file = Some(v.into()),
                "buffer_dir" => self.buffer_dir = Some(v.into()),
                "proxy" => self.proxy = Some(v),
                "host_root" => self.host_root = Some(v.into()),
                "allow_insecure" => {
                    self.allow_insecure = match v.as_str() {
                        "1" | "true" | "yes" => true,
                        "0" | "false" | "no" => false,
                        _ => return Err(format!("{var}: expected true or false")),
                    }
                }
                _ => unreachable!(),
            }
        }
        Ok(())
    }

    /// The monitor name, falling back to the host name made valid.
    pub fn monitor_name(&self) -> String {
        self.name.clone().unwrap_or_else(|| sanitize_name(&sysinfo::System::host_name().unwrap_or_default()))
    }

    pub fn endpoint(&self) -> Result<Endpoint, String> {
        let Some(ep) = self.endpoint.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Endpoint::Standalone);
        };
        if let Some(p) = ep.strip_prefix("unix://") {
            return if p.is_empty() {
                Err("endpoint: unix:// needs a path".into())
            } else {
                Ok(Endpoint::Unix(p.into()))
            };
        }
        if let Some(p) = ep.strip_prefix("pipe://") {
            return if p.is_empty() || p.contains(['/', '\\']) {
                Err("endpoint: pipe:// needs a pipe name".into())
            } else {
                Ok(Endpoint::Pipe(p.into()))
            };
        }
        if ep.starts_with("https://") || (ep.starts_with("http://") && self.allow_insecure) {
            return Ok(Endpoint::Http(ep.trim_end_matches('/').to_string()));
        }
        if ep.starts_with("http://") {
            return Err("endpoint: plain http:// is refused unless allow_insecure = true".into());
        }
        Err(format!("endpoint: {ep:?} is not https://, unix:// or pipe://"))
    }

    /// The token, from `token` or `token_file`.
    pub fn token(&self) -> Result<Option<String>, String> {
        if let Some(t) = &self.token {
            return Ok(Some(t.trim().to_string()));
        }
        match &self.token_file {
            Some(p) => std::fs::read_to_string(p)
                .map(|s| Some(s.trim().to_string()))
                .map_err(|e| format!("token_file {}: {e}", p.display())),
            None => Ok(None),
        }
    }

    /// The `[standalone]` config (defaults when absent).
    pub fn standalone_config(&self) -> Result<ServerConfig, String> {
        match &self.standalone {
            Some(v) => serde_json::from_value(v.clone()).map_err(|e| format!("standalone: {e}")),
            None => Ok(ServerConfig::default()),
        }
    }

    /// Every problem with the bootstrap itself (not `[standalone]` or `[overrides]`).
    pub fn validate(&self) -> Vec<String> {
        let mut errs = Vec::new();
        let name = self.monitor_name();
        if !valid_name(&name) {
            errs.push(format!("name: {name:?} must match [a-z0-9][a-z0-9._-]{{0,62}}"));
        }
        if self.token.is_some() && self.token_file.is_some() {
            errs.push("token and token_file are both set; keep one".into());
        }
        match self.endpoint() {
            Err(e) => errs.push(e),
            Ok(Endpoint::Http(_)) => match self.token() {
                Ok(Some(t)) if !t.starts_with("ket_krm_") => {
                    errs.push("token: a monitor or enrollment token starts with ket_krm_".into())
                }
                Ok(Some(_)) => {}
                Ok(None) => errs.push("token: required for an http(s) endpoint (token or token_file)".into()),
                Err(e) => errs.push(e),
            },
            Ok(_) => {}
        }
        if self.standalone.is_some() && !matches!(self.endpoint(), Ok(Endpoint::Standalone)) {
            errs.push("standalone: used only without an endpoint; the server config wins otherwise".into());
        }
        errs
    }

    /// The bootstrap as TOML with the token masked (`krm config print`).
    pub fn to_masked_toml(&self) -> String {
        let mut b = self.clone();
        if let Some(t) = &b.token {
            b.token = Some(mask(t));
        }
        toml::to_string_pretty(&b).unwrap_or_default()
    }
}

/// `ket_krm_…wxyz`: the prefix and the last four characters.
pub fn mask(token: &str) -> String {
    let tail: String = token.chars().rev().take(4).collect::<Vec<_>>().into_iter().rev().collect();
    if token.chars().count() <= 12 { "…".into() } else { format!("ket_krm_…{tail}") }
}

/// `[a-z0-9][a-z0-9._-]{0,62}`, plus `ket@<name>` for the self-monitors Ket creates (26 §10.1).
pub fn valid_name(s: &str) -> bool {
    s.strip_prefix("ket@").map_or_else(|| plain_name(s), plain_name)
}

fn plain_name(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b.len() <= 63
        && (b[0].is_ascii_lowercase() || b[0].is_ascii_digit())
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || b"._-".contains(c))
}

/// Lowercases and replaces what the name pattern does not allow (`WEB_1.local` → `web_1.local`).
pub fn sanitize_name(host: &str) -> String {
    let s: String = host
        .to_ascii_lowercase()
        .chars()
        .map(|c| if c.is_ascii_lowercase() || c.is_ascii_digit() || "._-".contains(c) { c } else { '-' })
        .collect();
    let s = s.trim_start_matches(['.', '_', '-']);
    let s: String = s.chars().take(63).collect();
    if s.is_empty() { "krm".into() } else { s }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn no_env(_: &str) -> Option<String> {
        None
    }

    #[test]
    fn parses_the_plan_example() {
        let b = Bootstrap::parse(
            r#"
name = "web-1"
endpoint = "https://ket.example.com/"
token = "ket_krm_abcdefghijklmnop"
ca_file = "/etc/krm/ca.pem"
buffer_dir = "/var/lib/krm/buffer"
host_root = "/host"

[overrides]
"collectors.disk.filters.mounts.include" = ["/data*"]

[standalone]
flush_interval = "30s"
"#,
        )
        .unwrap();
        assert_eq!(b.endpoint().unwrap(), Endpoint::Http("https://ket.example.com".into()));
        assert_eq!(b.overrides["collectors.disk.filters.mounts.include"], serde_json::json!(["/data*"]));
        // standalone with an endpoint is a mistake worth flagging
        assert!(b.validate().iter().any(|e| e.starts_with("standalone")));
        assert!(b.to_masked_toml().contains("ket_krm_…mnop"));
        assert!(!b.to_masked_toml().contains("abcdefgh"));
    }

    #[test]
    fn env_wins_over_the_file() {
        let mut b = Bootstrap::parse("name = \"a\"\nendpoint = \"https://x\"").unwrap();
        let env = |k: &str| match k {
            "KRM_NAME" => Some("from-env".to_string()),
            "KRM_TOKEN" => Some("ket_krm_0123456789abcdef".to_string()),
            "KRM_ALLOW_INSECURE" => Some("true".to_string()),
            _ => None,
        };
        b.apply_env(&env).unwrap();
        assert_eq!(b.name.as_deref(), Some("from-env"));
        assert!(b.allow_insecure);
        assert!(b.validate().is_empty(), "{:?}", b.validate());
        assert!(b.apply_env(&|k: &str| (k == "KRM_ALLOW_INSECURE").then(|| "maybe".to_string())).is_err());
    }

    #[test]
    fn endpoints_and_tokens() {
        let ep = |s: &str, insecure: bool| {
            Bootstrap { endpoint: Some(s.into()), allow_insecure: insecure, ..Default::default() }.endpoint()
        };
        assert_eq!(ep("unix:///var/lib/ket/krm.sock", false).unwrap(), Endpoint::Unix("/var/lib/ket/krm.sock".into()));
        assert_eq!(ep("pipe://ket-krm", false).unwrap(), Endpoint::Pipe("ket-krm".into()));
        assert!(ep("http://ket.local", false).is_err());
        assert!(ep("http://ket.local", true).is_ok());
        assert!(ep("ftp://x", true).is_err());
        assert_eq!(Bootstrap::default().endpoint().unwrap(), Endpoint::Standalone);

        let local =
            Bootstrap { name: Some("web@node1".into()), endpoint: Some("unix:///s".into()), ..Default::default() };
        assert!(local.validate().iter().any(|e| e.starts_with("name")), "@ is only for ket@ self-monitors");
        let local = Bootstrap { name: Some("node1".into()), endpoint: Some("unix:///s".into()), ..Default::default() };
        assert!(local.validate().is_empty(), "the local socket needs no token");
        let remote = Bootstrap { name: Some("n".into()), endpoint: Some("https://k".into()), ..Default::default() };
        assert!(remote.validate().iter().any(|e| e.contains("required")));
        let wrong = Bootstrap { token: Some("ket_sk_123456789012".into()), ..remote };
        assert!(wrong.validate().iter().any(|e| e.contains("ket_krm_")));
    }

    #[test]
    fn unknown_keys_are_errors() {
        assert!(Bootstrap::parse("nmae = \"typo\"").is_err());
    }

    #[test]
    fn missing_default_file_is_fine_explicit_is_not() {
        let missing = Path::new("definitely/not/here/krm.toml");
        assert!(Bootstrap::load(Some(missing), &no_env).is_err());
    }

    #[test]
    fn names() {
        assert!(valid_name("web-1"));
        assert!(valid_name("ket.node_2"));
        assert!(valid_name("ket@node-1"));
        assert!(!valid_name("ket@"));
        assert!(!valid_name("-web"));
        assert!(!valid_name("Web"));
        assert!(!valid_name(&"a".repeat(64)));
        assert_eq!(sanitize_name("WEB_1.Local"), "web_1.local");
        assert_eq!(sanitize_name("--"), "krm");
        assert!(valid_name(&sanitize_name("DESKTOP-ÄB 12")));
    }
}
