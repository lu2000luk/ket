//! Checks (26 §7.3): `http`, `tcp`, `ping`, `dns` and `tls`, run from the node, each phase timed. `krm.check.up` turns 0
//! after `fail_after` failures in a row and 1 after one success; the last error text goes into the status report.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use hickory_resolver::Resolver;
use hickory_resolver::config::{NameServerConfig, ResolverConfig};
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::proto::rr::RecordType;
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper::header::{HOST, HeaderValue, LOCATION, USER_AGENT};
use hyper_util::rt::TokioIo;
use reqwest::Url;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

use super::tls::{Certificate, Trust};
use super::{CustomSample, Run, clip, ping};
use crate::collect::selfmon::{CheckState, Stats};
use crate::config::custom::{Check, CheckKind, DnsType, Expect, dns_server, missing_secret, status_ranges};
use crate::scheduler::lock;

const MAX_REDIRECTS: usize = 10;
/// How much of a body or an answer `expect_body` and `expect` look at.
const MAX_LOOK: usize = 1 << 20;

pub struct Checker {
    pub check: Check,
    stats: Arc<Stats>,
    state: CheckState,
    trust: Option<Trust>,
    resolver: Option<Resolver<TokioRuntimeProvider>>,
    /// When the current run times out.
    until: Instant,
}

/// What a run measured so far; it survives a run that times out.
#[derive(Default)]
struct Seen {
    dns: Option<Duration>,
    connect: Option<Duration>,
    tls: Option<Duration>,
    first_byte: Option<Duration>,
    other: Vec<CustomSample>,
}

fn add(sum: &mut Option<Duration>, d: Duration) {
    *sum = Some(sum.unwrap_or_default() + d);
}

impl Seen {
    fn certificate(&mut self, c: &Certificate) {
        self.other.retain(|s| !s.name.starts_with("krm.check.tls."));
        self.other.push(CustomSample::of("krm.check.tls.days_left", c.days_left).label("issuer", c.issuer.clone()));
        self.other.push(CustomSample::of("krm.check.tls.valid", f64::from(u8::from(c.trust.is_ok()))));
    }
}

impl Checker {
    /// `known` is what the check was before a config change restarted it.
    pub fn new(check: Check, stats: Arc<Stats>, known: Option<&CheckState>) -> Self {
        let kind = check.kind.as_str();
        let state = known.filter(|k| k.kind == kind).cloned().unwrap_or(CheckState { kind, ..Default::default() });
        Self { check, stats, state, trust: None, resolver: None, until: Instant::now() }
    }

    pub async fn run(&mut self, timeout: Duration) -> Run {
        let started = Instant::now();
        self.until = started + timeout;
        let mut seen = Seen::default();
        let result = match tokio::time::timeout(timeout, self.probe(&mut seen, started, timeout)).await {
            Ok(r) => r,
            Err(_) => {
                let phase = match (seen.dns, seen.connect) {
                    (None, _) => "looking up the name",
                    (_, None) => "connecting",
                    _ => "waiting for the answer",
                };
                Err(format!("timed out after {timeout:?} while {phase}"))
            }
        };
        let total = started.elapsed();
        let error = result.err().map(|e| clip(&e, 500).to_string());
        self.state.decide(error.is_none(), self.check.fail_after.unwrap_or(2));
        self.state.error = error.clone();
        lock(&self.stats.checks).insert(self.check.name.clone(), self.state.clone());

        let mut samples = seen.other;
        if let Some(up) = self.state.up {
            samples.push(CustomSample::of("krm.check.up", f64::from(u8::from(up))));
        }
        for (name, d) in [
            ("krm.check.duration", Some(total)),
            ("krm.check.dns.duration", seen.dns),
            ("krm.check.connect.duration", seen.connect),
            ("krm.check.tls.duration", seen.tls),
            ("krm.check.first_byte.duration", seen.first_byte),
        ] {
            samples.extend(d.map(|d| CustomSample::of(name, d.as_secs_f64())));
        }
        for s in &mut samples {
            s.labels.retain(|(k, _)| !self.check.labels.contains_key(k));
            s.labels.push(("check".into(), self.check.name.clone()));
            s.labels.push(("kind".into(), self.check.kind.as_str().into()));
            s.labels.extend(self.check.labels.iter().map(|(k, v)| (k.clone(), v.clone())));
        }
        Run { samples, error }
    }

    async fn probe(&mut self, seen: &mut Seen, started: Instant, timeout: Duration) -> Result<(), String> {
        missing_secret(&self.check)?;
        match self.check.kind {
            CheckKind::Http => self.http(seen).await,
            CheckKind::Tcp => self.tcp(seen).await,
            CheckKind::Ping => self.ping(seen, started, timeout).await,
            CheckKind::Dns => self.dns(seen).await,
            CheckKind::Tls => self.tls(seen).await,
        }
    }

    fn host(&self) -> &str {
        self.check.host.as_deref().unwrap_or_default()
    }

    async fn secure(&mut self, tcp: TcpStream, name: &str, seen: &mut Seen) -> Result<TlsStream, String> {
        if self.trust.is_none() {
            self.trust = Some(Trust::load(self.check.ca_file.as_deref())?);
        }
        let trust = self.trust.as_ref().expect("just loaded");
        let t = Instant::now();
        let (stream, cert) = trust.handshake(tcp, name).await?;
        add(&mut seen.tls, t.elapsed());
        seen.certificate(&cert);
        if cert.trust.is_err() {
            // read again by the next run: the CA file or the trust store may be renewed by then
            self.trust = None;
        }
        match cert.trust {
            Err(e) if !self.check.tls_skip_verify => Err(e),
            _ => Ok(stream),
        }
    }

    async fn tls(&mut self, seen: &mut Seen) -> Result<(), String> {
        let host = self.host().to_string();
        let tcp = connect(&host, self.check.port.unwrap_or(443), self.until, seen).await?;
        let name = self.check.sni.clone().unwrap_or(host);
        self.secure(tcp, &name, seen).await.map(|_| ())
    }

    async fn tcp(&mut self, seen: &mut Seen) -> Result<(), String> {
        let mut s = connect(self.host(), self.check.port.unwrap_or(0), self.until, seen).await?;
        if let Some(t) = &self.check.send {
            s.write_all(t.as_bytes()).await.map_err(|e| format!("send: {e}"))?;
        }
        let Some(expect) = &self.check.expect else { return Ok(()) };
        let expect = Expect::parse(expect)?;
        let mut got = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            let n = s.read(&mut buf).await.map_err(|e| format!("read: {e}"))?;
            got.extend_from_slice(&buf[..n]);
            if expect.matches(&String::from_utf8_lossy(&got)) {
                return Ok(());
            }
            if n == 0 || got.len() > MAX_LOOK {
                return Err("the answer does not hold the expected text".into());
            }
        }
    }

    async fn ping(&mut self, seen: &mut Seen, started: Instant, timeout: Duration) -> Result<(), String> {
        let ip = resolve(self.host(), 0, seen).await?;
        // IPv4 first: some hosts publish an IPv6 address the node has no route to
        let ip = ip.iter().find(|a| a.is_ipv4()).unwrap_or(&ip[0]).ip();
        let mut pinger = ping::Pinger::new(ip).await?;
        let count = self.check.count.unwrap_or(3).max(1);
        let mut rtts = Vec::new();
        let mut last_error = None;
        for i in 0..count {
            // what is left of the timeout, shared by the requests still to send, with a margin to report them all
            let left = (timeout * 9 / 10).saturating_sub(started.elapsed()) / (count - i);
            match pinger.echo(i as u16, left).await {
                Ok(r) => rtts.extend(r),
                Err(e) => last_error = Some(e),
            }
            if i + 1 < count {
                tokio::time::sleep(Duration::from_millis(100).min(left / 10)).await;
            }
        }
        seen.other.push(CustomSample::of("krm.check.ping.loss", 1.0 - rtts.len() as f64 / f64::from(count)));
        let secs = || rtts.iter().map(Duration::as_secs_f64);
        if rtts.is_empty() {
            return Err(last_error.unwrap_or_else(|| format!("no reply from {ip} to {count} echo requests")));
        }
        seen.other.push(CustomSample::of("krm.check.ping.rtt.min", secs().fold(f64::INFINITY, f64::min)));
        seen.other.push(CustomSample::of("krm.check.ping.rtt.avg", secs().sum::<f64>() / rtts.len() as f64));
        seen.other.push(CustomSample::of("krm.check.ping.rtt.max", secs().fold(0.0, f64::max)));
        Ok(())
    }

    async fn dns(&mut self, seen: &mut Seen) -> Result<(), String> {
        if self.resolver.is_none() {
            let mut b = match &self.check.server {
                Some(s) => {
                    let addr = dns_server(s)?;
                    let mut ns = NameServerConfig::udp_and_tcp(addr.ip());
                    ns.connections.iter_mut().for_each(|c| c.port = addr.port());
                    Resolver::builder_with_config(
                        ResolverConfig::from_name_servers(vec![ns]),
                        TokioRuntimeProvider::default(),
                    )
                }
                None => Resolver::builder_tokio().map_err(|e| format!("the system's DNS settings: {e}; set server"))?,
            };
            let o = b.options_mut();
            // a cached answer would hide an outage
            o.cache_size = 0;
            o.use_hosts_file = hickory_resolver::config::ResolveHosts::Never;
            o.attempts = 1;
            self.resolver = Some(b.build().map_err(|e| e.to_string())?);
        }
        let record = match self.check.r#type.unwrap_or_default() {
            DnsType::A => RecordType::A,
            DnsType::Aaaa => RecordType::AAAA,
            DnsType::Caa => RecordType::CAA,
            DnsType::Cname => RecordType::CNAME,
            DnsType::Mx => RecordType::MX,
            DnsType::Ns => RecordType::NS,
            DnsType::Ptr => RecordType::PTR,
            DnsType::Soa => RecordType::SOA,
            DnsType::Srv => RecordType::SRV,
            DnsType::Txt => RecordType::TXT,
        };
        // fully qualified: the search domains of the machine would answer for another name
        let name = format!("{}.", self.host().trim_end_matches('.'));
        let t = Instant::now();
        let found = self.resolver.as_ref().expect("just built").lookup(name, record).await;
        seen.dns = Some(t.elapsed());
        let answers: Vec<String> = match &found {
            Ok(l) => l.answers().iter().filter(|r| r.record_type() == record).map(|r| r.data.to_string()).collect(),
            Err(_) => Vec::new(),
        };
        seen.other.push(CustomSample::of("krm.check.dns.answers", answers.len() as f64));
        found.map_err(|e| format!("{record} {}: {e}", self.host()))?;
        if answers.is_empty() {
            return Err(format!("no {record} record for {}", self.host()));
        }
        match &self.check.expect {
            Some(e) if !answers.iter().any(|a| Expect::parse(e).is_ok_and(|e| e.matches(a))) => {
                Err(format!("no record holds the expected text; got {}", clip(&answers.join(", "), 200)))
            }
            _ => Ok(()),
        }
    }

    async fn http(&mut self, seen: &mut Seen) -> Result<(), String> {
        let mut url = Url::parse(self.check.url.as_deref().unwrap_or_default()).map_err(|e| format!("url: {e}"))?;
        let origin = url.origin();
        let mut method = self.check.method.clone().unwrap_or_else(|| "GET".into()).to_uppercase();
        let mut body = self.check.body.clone().unwrap_or_default();
        for hop in 0.. {
            // configured headers may hold credentials: they stay with the origin they were written for
            let own = url.origin() == origin;
            let (status, location, text) = self.request(&url, &method, &body, own, seen).await?;
            seen.other.retain(|s| s.name != "krm.check.status_code");
            seen.other.push(CustomSample::of("krm.check.status_code", f64::from(status)));
            if let Some(to) = location.filter(|_| self.check.follow_redirects.unwrap_or(true)) {
                if hop == MAX_REDIRECTS {
                    return Err(format!("more than {MAX_REDIRECTS} redirects"));
                }
                url = url.join(&to).map_err(|e| format!("redirect to {to:?}: {e}"))?;
                if !["http", "https"].contains(&url.scheme()) {
                    return Err(format!("redirect to a {} URL", url.scheme()));
                }
                if status == 303 || (matches!(status, 301 | 302) && method == "POST") {
                    method = "GET".into();
                    body.clear();
                }
                continue;
            }
            let wanted = self.check.expect_status.as_deref().unwrap_or("200-399");
            if !status_ranges(wanted)?.iter().any(|(a, b)| (*a..=*b).contains(&status)) {
                return Err(format!("HTTP {status}, expected {wanted}"));
            }
            if let Some(e) = &self.check.expect_body
                && !Expect::parse(e)?.matches(&text)
            {
                return Err(format!("HTTP {status}, but the body does not hold the expected text"));
            }
            return Ok(());
        }
        unreachable!("the loop returns")
    }

    /// One request on its own connection: status, redirect target and the body when it is looked at.
    async fn request(
        &mut self,
        url: &Url,
        method: &str,
        body: &str,
        own: bool,
        seen: &mut Seen,
    ) -> Result<(u16, Option<String>, String), String> {
        let host = url.host_str().ok_or("the URL has no host")?.trim_matches(['[', ']']).to_string();
        let port = url.port_or_known_default().unwrap_or(80);
        let tcp = connect(&host, port, self.until, seen).await?;
        let _ = tcp.set_nodelay(true);
        let mut path = url.path().to_string();
        if let Some(q) = url.query() {
            path = format!("{path}?{q}");
        }
        let authority = match url.port() {
            Some(p) => format!("{}:{p}", url.host_str().unwrap_or_default()),
            None => url.host_str().unwrap_or_default().to_string(),
        };
        let mut req = hyper::Request::builder()
            .method(method)
            .uri(path)
            .body(Full::new(Bytes::from(body.to_string())))
            .map_err(|e| format!("request: {e}"))?;
        let h = req.headers_mut();
        h.insert(HOST, HeaderValue::try_from(authority).map_err(|e| e.to_string())?);
        h.insert(USER_AGENT, HeaderValue::from_static(concat!("krm/", env!("CARGO_PKG_VERSION"))));
        if own {
            for (k, v) in &self.check.headers {
                let k = hyper::header::HeaderName::try_from(k.as_str()).map_err(|e| format!("headers: {e}"))?;
                h.insert(k, HeaderValue::try_from(v.as_str()).map_err(|_| "headers: not a header value")?);
            }
        }
        let look = self.check.expect_body.is_some();
        if url.scheme() == "https" {
            let s = self.secure(tcp, &host, seen).await?;
            exchange(s, req, look, seen).await
        } else {
            exchange(tcp, req, look, seen).await
        }
    }
}

type TlsStream = tokio_rustls::client::TlsStream<TcpStream>;

async fn exchange<S: AsyncRead + AsyncWrite + Unpin + Send + 'static>(
    stream: S,
    req: hyper::Request<Full<Bytes>>,
    look: bool,
    seen: &mut Seen,
) -> Result<(u16, Option<String>, String), String> {
    let (mut send, conn) =
        hyper::client::conn::http1::handshake(TokioIo::new(stream)).await.map_err(|e| format!("HTTP: {e}"))?;
    let conn = tokio::spawn(conn);
    let _stop = AbortOnDrop(conn);
    let t = Instant::now();
    let resp = send.send_request(req).await.map_err(|e| format!("HTTP: {e}"))?;
    add(&mut seen.first_byte, t.elapsed());
    let status = resp.status().as_u16();
    let location = (resp.status().is_redirection())
        .then(|| resp.headers().get(LOCATION).and_then(|l| l.to_str().ok()).map(String::from))
        .flatten();
    let mut text = Vec::new();
    if look && location.is_none() {
        let mut body = resp.into_body();
        while let Some(frame) = body.frame().await {
            if let Ok(d) = frame.map_err(|e| format!("body: {e}"))?.into_data() {
                text.extend_from_slice(&d);
            }
            if text.len() >= MAX_LOOK {
                break;
            }
        }
    }
    Ok((status, location, String::from_utf8_lossy(&text).into_owned()))
}

struct AbortOnDrop<T>(tokio::task::JoinHandle<T>);

impl<T> Drop for AbortOnDrop<T> {
    fn drop(&mut self) {
        self.0.abort();
    }
}

async fn resolve(host: &str, port: u16, seen: &mut Seen) -> Result<Vec<SocketAddr>, String> {
    let t = Instant::now();
    let found = tokio::net::lookup_host((host, port)).await.map_err(|e| format!("cannot resolve {host}: {e}"))?;
    let addrs: Vec<SocketAddr> = found.collect();
    add(&mut seen.dns, t.elapsed());
    if addrs.is_empty() {
        return Err(format!("cannot resolve {host}: no address"));
    }
    Ok(addrs)
}

async fn connect(host: &str, port: u16, until: Instant, seen: &mut Seen) -> Result<TcpStream, String> {
    let addrs = resolve(host, port, seen).await?;
    let t = Instant::now();
    let s = first_that_connects(&addrs, until).await?;
    add(&mut seen.connect, t.elapsed());
    Ok(s)
}

/// Tries every address in the system's order. One that does not answer (IPv6 without a route) only uses its share of the
/// time left; the last one has all of it.
async fn first_that_connects(addrs: &[SocketAddr], until: Instant) -> Result<TcpStream, String> {
    let mut last = String::new();
    for (i, a) in addrs.iter().enumerate() {
        let others = (addrs.len() - i) as u32;
        let share = until.saturating_duration_since(Instant::now()) / others;
        let tried = async {
            if others == 1 {
                return TcpStream::connect(a).await;
            }
            let slow = |_| std::io::Error::other(format!("no answer within {share:?}"));
            tokio::time::timeout(share, TcpStream::connect(a)).await.map_err(slow)?
        };
        match tried.await {
            Ok(s) => return Ok(s),
            Err(e) => last = format!("cannot connect to {a}: {e}"),
        }
    }
    Err(last)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn an_address_without_an_answer_leaves_time_for_the_next() {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        // 192.0.2.0/24 is for documentation: nothing answers there
        let addrs = ["192.0.2.1:9".parse().unwrap(), l.local_addr().unwrap()];
        let until = Instant::now() + Duration::from_secs(2);
        assert!(first_that_connects(&addrs, until).await.is_ok() && Instant::now() < until);
    }
}
