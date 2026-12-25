//! Scrape targets (26 §7.2): Prometheus text, OpenMetrics or JSON over HTTP(S), with Prometheus' relabel rules.

use std::time::{Duration, Instant};

use regex::Regex;
use reqwest::header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, HeaderMap, HeaderName, HeaderValue};

use super::{CustomSample, Run, clip, exec::json_samples, promtext};
use crate::config::custom::{Relabel, RelabelAction, ScrapeFormat, ScrapeTarget, missing_secret};
use crate::semconv::Kind;
use crate::transport::client::{describe, install_crypto};

const DEFAULT_MAX_SERIES: usize = 10_000;
const DEFAULT_MAX_BODY: u64 = 16 << 20;
const MAX_REDIRECTS: usize = 5;
const ACCEPT_TEXT: &str =
    "application/openmetrics-text;version=1.0.0;q=0.6,text/plain;version=0.0.4;q=0.5,application/json;q=0.2,*/*;q=0.1";

pub struct Scraper {
    pub target: ScrapeTarget,
    url_label: String,
    rules: Vec<Rule>,
    /// Kept between scrapes so the connection is too; built by the first one.
    client: Option<reqwest::Client>,
}

struct Rule {
    rule: Relabel,
    regex: Regex,
}

impl Rule {
    fn new(r: &Relabel) -> Result<Self, String> {
        let src = r.regex.as_deref().unwrap_or("(.*)");
        let regex = Regex::new(&format!("^(?s:{src})$")).map_err(|e| format!("bad regex: {e}"))?;
        Ok(Self { rule: r.clone(), regex })
    }

    /// false drops the sample.
    fn apply(&self, s: &mut CustomSample) -> bool {
        let value = |l: &str| match l {
            "__name__" => s.name.as_ref(),
            l => s.labels.iter().find(|(k, _)| k == l).map_or("", |(_, v)| v.as_str()),
        };
        let joined = self.rule.source_labels.iter().map(|l| value(l)).collect::<Vec<_>>().join(";");
        let caps = self.regex.captures(&joined);
        match self.rule.action {
            RelabelAction::Keep => caps.is_some(),
            RelabelAction::Drop => caps.is_none(),
            RelabelAction::Replace => {
                let (Some(caps), Some(target)) = (caps, &self.rule.target_label) else { return true };
                let mut new = String::new();
                caps.expand(self.rule.replacement.as_deref().unwrap_or("$1"), &mut new);
                if target == "__name__" {
                    s.name = new.into();
                    return !s.name.is_empty();
                }
                s.labels.retain(|(k, _)| k != target);
                if !new.is_empty() {
                    s.labels.push((target.clone(), new));
                }
                true
            }
        }
    }
}

/// The URL without credentials, query and fragment: they may hold a secret, and labels are stored in the clear.
fn url_label(url: &str) -> String {
    let Ok(mut u) = reqwest::Url::parse(url) else { return String::new() };
    let _ = u.set_username("");
    let _ = u.set_password(None);
    u.set_query(None);
    u.set_fragment(None);
    u.to_string()
}

impl Scraper {
    pub fn new(target: ScrapeTarget) -> Self {
        // patterns were compiled by the config check
        let rules = target.metric_relabel.iter().filter_map(|r| Rule::new(r).ok()).collect();
        Self { url_label: url_label(&target.url), rules, client: None, target }
    }

    pub async fn run(&mut self, timeout: Duration) -> Run {
        let started = Instant::now();
        let fetched = match tokio::time::timeout(timeout, self.fetch()).await {
            Ok(r) => r,
            Err(_) => Err(format!("no complete answer within {timeout:?}; raise its timeout if the endpoint is slow")),
        };
        let (mut samples, error, up) = match fetched.and_then(|(body, format)| self.parse(&body, format)) {
            Ok((s, 0)) => (s, None, true),
            Ok((s, cut)) => {
                let e = format!("{cut} samples over max_series were cut; raise it, or drop series with metric_relabel");
                (s, Some(e), true)
            }
            Err(e) => (Vec::new(), Some(e), false),
        };
        let kept = samples.len() as f64;
        self.add_labels(&mut samples);
        for (name, v) in [
            ("krm.scrape.up", f64::from(u8::from(up))),
            ("krm.scrape.duration", started.elapsed().as_secs_f64()),
            ("krm.scrape.samples", kept),
        ] {
            let mut s = [CustomSample::of(name, v)];
            self.add_labels(&mut s);
            samples.extend(s);
        }
        Run { samples, error }
    }

    fn add_labels(&self, samples: &mut [CustomSample]) {
        let ours = [("scrape.target", self.target.name.as_str()), ("scrape.url", &self.url_label)];
        for s in samples {
            for (k, v) in ours.into_iter().chain(self.target.labels.iter().map(|(k, v)| (k.as_str(), v.as_str()))) {
                match s.labels.iter_mut().find(|(l, _)| l == k) {
                    Some(_) if self.target.honor_labels => continue,
                    Some((l, _)) => *l = format!("exported_{k}"),
                    None => {}
                }
                s.labels.push((k.to_string(), v.to_string()));
            }
        }
    }

    fn client(&mut self) -> Result<reqwest::Client, String> {
        if let Some(c) = &self.client {
            return Ok(c.clone());
        }
        install_crypto();
        let mut headers = HeaderMap::new();
        headers.insert(ACCEPT, HeaderValue::from_static(ACCEPT_TEXT));
        if let Some(a) = &self.target.auth {
            for (k, v) in &a.headers {
                let (k, v) = (HeaderName::try_from(k.as_str()), HeaderValue::try_from(v.as_str()));
                headers.insert(k.map_err(|e| e.to_string())?, v.map_err(|_| "auth.headers: not a header value")?);
            }
            if let Some(t) = &a.bearer {
                let v = HeaderValue::try_from(format!("Bearer {t}")).map_err(|_| "auth.bearer: not a token")?;
                headers.insert(AUTHORIZATION, v);
            }
        }
        let mut b = reqwest::Client::builder()
            .user_agent(concat!("krm/", env!("CARGO_PKG_VERSION")))
            .default_headers(headers)
            // the headers and the query may hold credentials: they stay with the origin they were written for
            .redirect(reqwest::redirect::Policy::custom(|a| {
                let first = &a.previous()[0];
                if a.previous().len() > MAX_REDIRECTS {
                    a.error("too many redirects")
                } else if a.url().origin() == first.origin() {
                    a.follow()
                } else {
                    a.stop()
                }
            }))
            .no_proxy();
        if let Some(t) = &self.target.tls {
            if t.skip_verify {
                b = b.tls_danger_accept_invalid_certs(true);
            }
            if let Some(p) = &t.ca_file {
                let pem = std::fs::read(p).map_err(|e| format!("tls.ca_file {p}: {e}"))?;
                let certs = reqwest::Certificate::from_pem_bundle(&pem).map_err(|e| format!("tls.ca_file {p}: {e}"))?;
                b = b.tls_certs_merge(certs);
            }
        }
        let c = b.build().map_err(|e| describe(&e))?;
        self.client = Some(c.clone());
        Ok(c)
    }

    async fn fetch(&mut self) -> Result<(String, ScrapeFormat), String> {
        missing_secret(&self.target)?;
        let mut req = self.client()?.get(&self.target.url);
        if let Some((u, p)) = self.target.auth.as_ref().and_then(|a| a.username.as_ref().zip(a.password.as_ref())) {
            req = req.basic_auth(u, Some(p));
        }
        // the URL may carry a secret in its query, so errors leave it out
        let mut resp = req.send().await.map_err(|e| {
            if e.is_connect() {
                // the next run reads the CAs again: a renewed ca_file or trust store helps without a restart
                self.client = None;
            }
            describe(&e.without_url())
        })?;
        if !resp.status().is_success() {
            let hint = match resp.status().as_u16() {
                401 | 403 => "; check auth",
                404 => "; check the path of url",
                300..=399 => "; it redirects to another origin: set url to the address it ends at",
                _ => "",
            };
            return Err(format!("HTTP {}{hint}", resp.status()));
        }
        let ct = resp.headers().get(CONTENT_TYPE).and_then(|v| v.to_str().ok()).unwrap_or("").to_lowercase();
        let format = match self.target.format {
            ScrapeFormat::Auto if ct.contains("json") => ScrapeFormat::Json,
            f => f,
        };
        let max = self.target.max_body_bytes.unwrap_or(DEFAULT_MAX_BODY) as usize;
        let mut body = Vec::new();
        while let Some(chunk) = resp.chunk().await.map_err(|e| describe(&e.without_url()))? {
            if body.len() + chunk.len() > max {
                return Err(format!("the body is over {max} bytes; raise max_body_bytes"));
            }
            body.extend_from_slice(&chunk);
        }
        Ok((String::from_utf8_lossy(&body).into_owned(), format))
    }

    /// The samples left after relabeling, and how many `max_series` cut.
    fn parse(&self, body: &str, format: ScrapeFormat) -> Result<(Vec<CustomSample>, usize), String> {
        let max = self.target.max_series.map_or(DEFAULT_MAX_SERIES, |n| n as usize);
        let keep = |s: &mut CustomSample| self.rules.iter().all(|r| r.apply(s));
        let mut samples = if format == ScrapeFormat::Json {
            if self.target.json_paths.is_empty() {
                return Err("the endpoint answers JSON; set format: json and json_paths".into());
            }
            let v = serde_json::from_str(body).map_err(|e| format!("not JSON: {e}: {:?}", clip(body, 80)))?;
            json_samples(&v, &self.target.json_paths, |name, value| CustomSample {
                name,
                kind: Kind::Gauge,
                unit: "".into(),
                labels: Vec::new(),
                value,
            })?
        } else {
            return promtext::parse(body, max, keep).map_err(|e| format!("not Prometheus text: {e}"));
        };
        samples.retain_mut(keep);
        let cut = samples.len().saturating_sub(max);
        samples.truncate(max);
        Ok((samples, cut))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn scraper(v: serde_json::Value) -> Scraper {
        let mut o = json!({"name": "t", "url": "http://u:p@h:1/m?token=x#f"});
        o.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
        Scraper::new(serde_json::from_value(o).unwrap())
    }

    #[test]
    fn relabeling() {
        let s = scraper(json!({"metric_relabel": [
            {"action": "drop", "source_labels": ["__name__"], "regex": "go_.*"},
            {"action": "keep", "source_labels": ["__name__", "env"], "regex": "[^;]+;prod"},
            {"action": "replace", "source_labels": ["host"], "regex": "([^.]+)\\..*", "target_label": "short", "replacement": "h-$1"},
            {"action": "replace", "target_label": "env", "replacement": ""},
            {"action": "replace", "source_labels": ["__name__"], "regex": "app_(.*)", "target_label": "__name__"}
        ]}));
        let text = "go_threads{env=\"prod\"} 1\napp_x{env=\"dev\"} 1\napp_y{env=\"prod\",host=\"web.fra\"} 2\n";
        let (out, cut) = s.parse(text, ScrapeFormat::Auto).unwrap();
        assert_eq!((out.len(), cut), (1, 0));
        assert_eq!(out[0].name, "y");
        assert_eq!(out[0].labels, vec![("host".into(), "web.fra".into()), ("short".into(), "h-web".into())]);
    }

    #[test]
    fn label_conflicts_caps_and_the_url_label() {
        let text = "a{scrape_x=\"1\",team=\"theirs\"} 1\nb 2\nc 3\n";
        for (honor, want) in [(false, ("exported_team", "ours")), (true, ("team", "theirs"))] {
            let s = scraper(json!({"honor_labels": honor, "labels": {"team": "ours"}, "max_series": 2}));
            assert_eq!(s.url_label, "http://h:1/m");
            let (mut out, cut) = s.parse(text, ScrapeFormat::Prometheus).unwrap();
            assert_eq!((out.len(), cut), (2, 1));
            s.add_labels(&mut out);
            let get = |k: &str| out[0].labels.iter().find(|(l, _)| l == k).map(|(_, v)| v.as_str());
            assert_eq!(get(want.0), Some("theirs"));
            assert_eq!(get("team"), Some(want.1));
            assert_eq!(get("scrape.target"), Some("t"));
        }
    }

    #[test]
    fn json_bodies() {
        let s = scraper(json!({"format": "json", "json_paths": {"depth": "$.q.depth"}}));
        assert_eq!(s.parse(r#"{"q": {"depth": 3}}"#, ScrapeFormat::Json).unwrap().0[0].value, 3.0);
        assert!(s.parse("<html>", ScrapeFormat::Json).unwrap_err().contains("not JSON"));
        assert!(scraper(json!({})).parse("{}", ScrapeFormat::Json).unwrap_err().contains("json_paths"));
    }
}
