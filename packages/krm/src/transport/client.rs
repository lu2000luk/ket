//! HTTP to Ket (26 §8.1, §9.3): one reqwest client per endpoint (HTTPS through rustls with the system trust store
//! plus `ca_file` and an optional proxy, or a Unix socket / Windows named pipe with no token), and the agent API calls
//! `hello`, the config long poll, the config ack, the status report and native ingest.

use std::time::Duration;

use reqwest::{Client, StatusCode, header};
use serde::Deserialize;
use serde_json::Value;

use super::Outcome;
use crate::config::{Bootstrap, Endpoint};

/// `<version> (<os>; <arch>)`, sent as `krm-agent` on every request.
pub fn agent_header() -> String {
    let (os, arch) = crate::platform();
    format!("{} ({os}; {arch})", crate::VERSION)
}

/// rustls needs a process-wide crypto provider; installing twice is harmless.
/// shortcut: ring has no post-quantum key exchange (deprecated in rustls 0.23.48); move to aws-lc-rs once its musl
/// and FreeBSD cross builds are checked in `krm.yml`.
#[allow(deprecated)]
pub fn install_crypto() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

/// A client for `ep`. Local endpoints get a client bound to the socket or pipe; their URLs use `http://localhost`.
pub fn http_client(b: &Bootstrap, ep: &Endpoint) -> Result<Client, String> {
    install_crypto();
    let mut cb = Client::builder().user_agent(format!("krm/{}", agent_header()));
    match ep {
        Endpoint::Unix(path) => {
            #[cfg(unix)]
            {
                cb = cb.unix_socket(path.clone());
            }
            #[cfg(not(unix))]
            return Err(format!(
                "endpoint unix://{}: Unix sockets need a Unix OS; use pipe:// on Windows",
                path.display()
            ));
        }
        Endpoint::Pipe(name) => {
            #[cfg(windows)]
            {
                cb = cb.windows_named_pipe(format!(r"\\.\pipe\{name}"));
            }
            #[cfg(not(windows))]
            return Err(format!("endpoint pipe://{name}: named pipes are Windows only; use unix://"));
        }
        Endpoint::Http(_) | Endpoint::Standalone => {
            if let Some(ca) = &b.ca_file {
                let pem = std::fs::read(ca).map_err(|e| format!("ca_file {}: {e}", ca.display()))?;
                let certs = reqwest::Certificate::from_pem_bundle(&pem).map_err(|e| format!("ca_file: {e}"))?;
                cb = cb.tls_certs_merge(certs);
            }
            if let Some(p) = &b.proxy {
                cb = cb.proxy(reqwest::Proxy::all(p).map_err(|e| format!("proxy: {e}"))?);
            }
        }
    }
    cb.build().map_err(|e| format!("http client: {e}"))
}

/// Base URL requests go to: the endpoint, or `http://localhost` over a socket or pipe.
pub fn base_url(ep: &Endpoint) -> String {
    match ep {
        Endpoint::Http(u) => u.clone(),
        _ => "http://localhost".into(),
    }
}

/// An agent API error: the HTTP status (none for a network error), `Retry-After`, and the message.
#[derive(Debug, Clone, PartialEq)]
pub struct ApiError {
    pub status: Option<u16>,
    pub retry_after: Option<Duration>,
    pub message: String,
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self.status {
            Some(s) => write!(f, "HTTP {s}: {}", self.message),
            None => write!(f, "{}", self.message),
        }
    }
}

impl ApiError {
    pub fn outcome(&self) -> Outcome {
        match self.status {
            None => Outcome::Retry(None, self.message.clone()),
            Some(s) => super::classify(s, self.retry_after, &self.message),
        }
    }
}

/// `Retry-After` in seconds (HTTP dates are treated as absent).
pub fn retry_after(h: &header::HeaderMap) -> Option<Duration> {
    h.get(header::RETRY_AFTER)?.to_str().ok()?.trim().parse::<u64>().ok().map(Duration::from_secs)
}

/// The problem+json `detail`/`title` of an error body, else the body itself (cut to 300 bytes).
fn problem_message(body: &str) -> String {
    let v: Option<Value> = serde_json::from_str(body).ok();
    let m = v.as_ref().and_then(|v| v.get("detail").or_else(|| v.get("title"))).and_then(Value::as_str);
    let s = m.map_or_else(|| body.trim().to_string(), str::to_string);
    s.chars().take(300).collect()
}

/// A config version as Ket sends it (`krm.hello`, `krm.config_poll`).
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct ConfigVersion {
    pub id: String,
    #[serde(default)]
    pub version: i64,
    #[serde(default)]
    pub sha256: String,
    pub config: Value,
}

/// The `krm.hello` answer (fields a newer Ket adds are ignored).
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Hello {
    pub monitor_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub protocol: u32,
    #[serde(default)]
    pub server_time_ms: i64,
    #[serde(default)]
    pub latest_agent_version: Option<String>,
    #[serde(default)]
    pub update_available: bool,
    /// After an enrollment: the monitor's own token, once.
    #[serde(default)]
    pub token: Option<String>,
    #[serde(default)]
    pub config: Option<ConfigVersion>,
    #[serde(default)]
    pub poll_wait_s: Option<u64>,
    #[serde(default)]
    pub status_interval_s: Option<u64>,
}

#[derive(Debug, Clone)]
pub struct Api {
    client: Client,
    base: String,
    token: Option<String>,
    timeout: Duration,
}

impl Api {
    pub fn new(client: Client, base: String, token: Option<String>, timeout: Duration) -> Self {
        Self { client, base, token, timeout }
    }

    pub fn client(&self) -> &Client {
        &self.client
    }

    pub fn base(&self) -> &str {
        &self.base
    }

    pub fn token(&self) -> Option<&str> {
        self.token.as_deref()
    }

    pub fn set_token(&mut self, token: Option<String>) {
        self.token = token;
    }

    pub fn set_timeout(&mut self, t: Duration) {
        self.timeout = t;
    }

    fn req(&self, method: reqwest::Method, path: &str) -> reqwest::RequestBuilder {
        let mut r = self
            .client
            .request(method, format!("{}{path}", self.base))
            .header("krm-agent", agent_header())
            .timeout(self.timeout);
        if let Some(t) = &self.token {
            r = r.bearer_auth(t);
        }
        r
    }

    async fn call(&self, r: reqwest::RequestBuilder) -> Result<(StatusCode, String), ApiError> {
        let resp = r.send().await.map_err(|e| ApiError { status: None, retry_after: None, message: describe(&e) })?;
        let status = resp.status();
        let ra = retry_after(resp.headers());
        let body = resp.text().await.unwrap_or_default();
        if status.is_success() || status == StatusCode::NOT_MODIFIED {
            Ok((status, body))
        } else {
            Err(ApiError { status: Some(status.as_u16()), retry_after: ra, message: problem_message(&body) })
        }
    }

    fn parse<T: for<'de> Deserialize<'de>>(body: &str, what: &str) -> Result<T, ApiError> {
        serde_json::from_str(body).map_err(|e| ApiError {
            status: Some(200),
            retry_after: None,
            message: format!("{what}: {e}"),
        })
    }

    pub async fn hello(&self, body: &Value) -> Result<Hello, ApiError> {
        let (_, b) = self.call(self.req(reqwest::Method::POST, "/krm/v1/hello").json(body)).await?;
        Self::parse(&b, "hello answer")
    }

    /// The long poll: `Ok(None)` when the config is still `have` after `wait_s` (304).
    pub async fn config_poll(&self, have: Option<&str>, wait_s: u64) -> Result<Option<ConfigVersion>, ApiError> {
        let mut q = vec![("wait", wait_s.to_string())];
        if let Some(h) = have {
            q.push(("have", h.to_string()));
        }
        let r = self
            .req(reqwest::Method::GET, "/krm/v1/config")
            .query(&q)
            .timeout(self.timeout + Duration::from_secs(wait_s + 15));
        let (status, b) = self.call(r).await?;
        if status == StatusCode::NOT_MODIFIED {
            return Ok(None);
        }
        #[derive(Deserialize)]
        struct Poll {
            #[serde(default)]
            changed: Option<bool>,
            config: Option<ConfigVersion>,
        }
        let p: Poll = Self::parse(&b, "config answer")?;
        Ok(if p.changed == Some(false) { None } else { p.config })
    }

    pub async fn config_ack(&self, body: &Value) -> Result<(), ApiError> {
        self.call(self.req(reqwest::Method::POST, "/krm/v1/config/ack").json(body)).await.map(|_| ())
    }

    pub async fn status(&self, body: &Value) -> Result<(), ApiError> {
        self.call(self.req(reqwest::Method::POST, "/krm/v1/status").json(body)).await.map(|_| ())
    }

    /// `POST /krm/v1/ingest` with an encoded batch.
    pub async fn ingest(&self, body: Vec<u8>, encoding: Option<&str>) -> Outcome {
        let mut r =
            self.req(reqwest::Method::POST, "/krm/v1/ingest").header(header::CONTENT_TYPE, crate::proto::CONTENT_TYPE);
        if let Some(e) = encoding {
            r = r.header(header::CONTENT_ENCODING, e);
        }
        match self.call(r.body(body)).await {
            Ok((_, b)) => {
                let v: Value = serde_json::from_str(&b).unwrap_or(Value::Null);
                Outcome::Ok {
                    config_version: v
                        .get("config_version")
                        .and_then(|c| c.as_str().map(str::to_string).or_else(|| c.as_i64().map(|n| n.to_string()))),
                    duplicate: v.get("duplicate").and_then(Value::as_bool).unwrap_or(false),
                }
            }
            Err(e) => e.outcome(),
        }
    }
}

/// A network error without the URL's query (tokens never travel in URLs, but keep messages short).
pub fn describe(e: &reqwest::Error) -> String {
    let kind = if e.is_timeout() {
        "timed out"
    } else if e.is_connect() {
        "could not connect"
    } else {
        "request failed"
    };
    let mut msg = kind.to_string();
    let mut src: Option<&dyn std::error::Error> = std::error::Error::source(e);
    while let Some(s) = src {
        msg = format!("{msg}: {s}");
        src = s.source();
    }
    msg.chars().take(300).collect()
}
