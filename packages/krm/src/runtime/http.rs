//! The HTTP side of runtime endpoints: one client per target with its credentials and limits.

use std::time::Duration;

use reqwest::header::{ACCEPT, HeaderMap, HeaderName, HeaderValue};

use crate::collect::CollectError;
use crate::config::runtimes::{RuntimeAuth, RuntimeTarget};

pub struct Client {
    http: reqwest::Client,
    base: reqwest::Url,
    headers: HeaderMap,
    auth: RuntimeAuth,
    max_body: u64,
    /// Secrets that did not resolve: nothing is sent without them.
    missing: Option<String>,
}

fn failed(e: impl std::fmt::Display) -> CollectError {
    CollectError::Failed(e.to_string())
}

/// The first `vault:` reference the server could not resolve among `values`.
pub fn unresolved<'a>(values: impl IntoIterator<Item = &'a str>) -> Option<String> {
    values.into_iter().find(|v| v.starts_with("vault:")).map(|v| {
        let name = v.trim_start_matches("vault:");
        format!("the vault secret {name:?} is not set: add it under Secrets in the monitor's environment")
    })
}

impl Client {
    pub fn new(t: &RuntimeTarget, endpoint: &str, timeout: Duration) -> Result<Self, CollectError> {
        crate::transport::client::install_crypto();
        let base = reqwest::Url::parse(endpoint).map_err(|e| failed(format!("endpoint {endpoint:?}: {e}")))?;
        let http = reqwest::Client::builder()
            .timeout(timeout)
            // credentials go to the endpoint the target names and nowhere else
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(concat!("krm/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(failed)?;
        let mut headers = HeaderMap::new();
        let secret = |v: &str| {
            let mut v = HeaderValue::from_str(v).map_err(|_| failed("a header value holds a control character"))?;
            v.set_sensitive(true);
            Ok::<_, CollectError>(v)
        };
        for (k, v) in &t.headers {
            let name = HeaderName::from_bytes(k.as_bytes()).map_err(|_| failed(format!("bad header name {k:?}")))?;
            headers.insert(name, secret(v)?);
        }
        let auth = t.auth.clone().unwrap_or_default();
        let secrets = t.headers.values().chain(&auth.password).chain(&auth.bearer_token).chain(&auth.username);
        let missing = unresolved(secrets.map(String::as_str));
        Ok(Self { http, base, headers, auth, max_body: t.options.max_body_bytes, missing })
    }

    /// The endpoint, or `default` on it when the target names no path.
    pub fn url(&self, default: &str) -> reqwest::Url {
        if self.base.path() != "/" || self.base.query().is_some() {
            return self.base.clone();
        }
        self.at(default)
    }

    /// `path` on the endpoint's host, whatever path the target names.
    pub fn at(&self, path: &str) -> reqwest::Url {
        self.base.join(path).unwrap_or_else(|_| self.base.clone())
    }

    pub async fn get(&self, url: reqwest::Url, accept: &'static str) -> Result<Vec<u8>, CollectError> {
        self.send(self.http.get(url.clone()).header(ACCEPT, accept), url).await
    }

    pub async fn post_json(&self, default: &str, body: &serde_json::Value) -> Result<Vec<u8>, CollectError> {
        let url = self.url(default);
        self.send(self.http.post(url.clone()).json(body), url).await
    }

    async fn send(&self, req: reqwest::RequestBuilder, url: reqwest::Url) -> Result<Vec<u8>, CollectError> {
        if let Some(m) = &self.missing {
            return Err(CollectError::Failed(m.clone()));
        }
        // never the query: it may carry a token
        let shown = format!("{}{}", url.origin().ascii_serialization(), url.path());
        let req = match &self.auth {
            RuntimeAuth { bearer_token: Some(t), .. } => req.bearer_auth(t),
            RuntimeAuth { username: None, password: None, .. } => req,
            a => req.basic_auth(a.username.as_deref().unwrap_or(""), a.password.as_deref()),
        };
        let mut resp = req.headers(self.headers.clone()).send().await.map_err(|e| {
            if e.is_timeout() {
                failed(format!("{shown} did not answer in time: raise the target's timeout"))
            } else if e.is_connect() {
                CollectError::Unavailable(format!("cannot connect to {shown}: check the endpoint and that it listens"))
            } else {
                failed(format!("{shown}: {}", e.without_url()))
            }
        })?;
        match resp.status().as_u16() {
            200..=299 => {}
            401 | 403 => {
                return Err(CollectError::PermissionDenied(format!(
                    "{shown} answered {}: set the target's auth or headers",
                    resp.status()
                )));
            }
            404 => return Err(CollectError::Unavailable(format!("{shown} answered 404: check the endpoint's path"))),
            _ => return Err(failed(format!("{shown} answered {}", resp.status()))),
        }
        let mut body = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|e| failed(format!("{shown}: {}", e.without_url())))? {
            body.extend_from_slice(&chunk);
            if body.len() as u64 > self.max_body {
                let max = self.max_body;
                return Err(failed(format!("{shown} answered more than {max} bytes: raise options.max_body_bytes")));
            }
        }
        Ok(body)
    }
}
