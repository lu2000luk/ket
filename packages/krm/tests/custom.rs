//! Custom collection against fakes (26 §7, §20): scrapes, checks with TLS expiry, and through the whole agent the log
//! tailing with a restart and the local OTLP receiver across an outage of Ket.

mod fake;

use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fake::{FakeCollector, FakeKet, Req, Resp, serve_tcp, wait_for};
use krm::agent::{self, Options};
use krm::collect::host::{RecordedHost, Snapshot};
use krm::collect::selfmon::Stats;
use krm::config::custom::{Check, ScrapeTarget};
use krm::config::{Bootstrap, ServerConfig};
use krm::custom::Run;
use krm::custom::checks::Checker;
use krm::custom::scrape::Scraper;
use krm::proto::Signal;
use krm::scheduler;
use opentelemetry_proto::tonic::collector::trace::v1::ExportTraceServiceRequest;
use opentelemetry_proto::tonic::common::v1::KeyValue;
use opentelemetry_proto::tonic::common::v1::any_value::Value as Any;
use prost::Message;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::watch;

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("krm-cu-{name}-{:x}", krm::proto::random_u64()));
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn value(r: &Run, name: &str) -> Option<f64> {
    r.samples.iter().find(|s| s.name == name).map(|s| s.value)
}

fn checker(v: Value) -> Checker {
    let mut o = json!({"name": "c"});
    o.as_object_mut().unwrap().extend(v.as_object().unwrap().clone());
    let c: Check = serde_json::from_value(o.clone()).unwrap();
    let cfg: ServerConfig = serde_json::from_value(json!({"collectors": {"checks": {"checks": [o]}}})).unwrap();
    assert!(cfg.validate().is_empty(), "{:?}", cfg.validate());
    Checker::new(c, Arc::new(Stats::default()), None)
}

const LONG: Duration = Duration::from_secs(10);

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scrape_targets() {
    let addr = serve_tcp(Arc::new(|req: Req| {
        Box::pin(async move {
            let text = |s: &str| Resp { status: 200, headers: vec![], body: s.as_bytes().to_vec() };
            match req.path.as_str() {
                "/metrics" if req.headers.get("authorization").is_some_and(|a| a == "Bearer t0k") => {
                    assert!(req.headers["accept"].contains("openmetrics"));
                    text("# TYPE jobs_total counter\njobs_total{monitor=\"theirs\",q=\"a\"} 7\nother 1\n")
                }
                "/metrics" => Resp::empty(401),
                "/slow" => {
                    tokio::time::sleep(Duration::from_secs(30)).await;
                    text("")
                }
                _ => Resp::json(200, json!({"q": [{"n": 1}, {"n": 2}]})),
            }
        })
    }))
    .await;
    let url = |p: &str| format!("http://{addr}{p}");
    let cfg: ServerConfig =
        serde_json::from_value(json!({"labels": {"dc": "fra1"}, "collectors": {"scrape": {"targets": [
            {"name": "app", "url": url("/metrics?token=x"), "auth": {"bearer": "t0k"},
                "metric_relabel": [{"action": "drop", "source_labels": ["__name__"], "regex": "other"}]},
            {"name": "denied", "url": url("/metrics")},
            {"name": "slow", "url": url("/slow"), "timeout": "300ms"},
            {"name": "json", "url": url("/json"), "format": "json", "json_paths": {"queue.size": "$.q[*].n"}},
            {"name": "gone", "url": "http://127.0.0.1:1/metrics", "timeout": "4s"}
        ]}}}))
        .unwrap();
    assert!(cfg.validate().is_empty(), "{:?}", cfg.validate());
    let host = Arc::new(RecordedHost::new(vec![Snapshot::default()]));
    let run = move || scheduler::run_once(&cfg, Some("scrape"), host, Duration::ZERO);
    let (points, results) = tokio::task::spawn_blocking(run).await.unwrap();

    let label = |p: &krm::series::Point, k: &str| {
        p.series.labels.iter().find(|(l, _)| l == k).map(|(_, v)| v.clone()).unwrap_or_default()
    };
    let up = |t: &str| {
        let p = points.iter().find(|p| p.series.name == "krm.scrape.up" && label(p, "scrape.target") == t);
        p.unwrap_or_else(|| panic!("{t}")).value
    };
    assert_eq!((up("app"), up("denied"), up("slow"), up("json"), up("gone")), (1.0, 0.0, 0.0, 1.0, 0.0));
    let jobs = points.iter().find(|p| p.series.name == "jobs_total").unwrap();
    assert_eq!(jobs.value, 7.0);
    assert_eq!((label(jobs, "monitor"), label(jobs, "exported_monitor")), ("test".into(), "theirs".into()));
    assert_eq!((label(jobs, "dc"), label(jobs, "scrape.url")), ("fra1".into(), url("/metrics")));
    assert!(!points.iter().any(|p| p.series.name == "other"));
    assert_eq!(points.iter().filter(|p| p.series.name == "queue.size").count(), 2);
    let err = results[0].1.as_ref().unwrap_err().to_string();
    for needle in ["denied: HTTP 401", "check auth", "slow: no complete answer", "gone: could not connect"] {
        assert!(err.contains(needle), "missing {needle} in {err}");
    }
    assert!(!err.contains("token=x") && !err.contains("t0k"), "{err}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn scrape_credentials_stay_with_their_origin() {
    let other = serve_tcp(Arc::new(|req: Req| {
        Box::pin(async move {
            assert!(!req.headers.contains_key("x-api-key"), "the key left its origin");
            Resp { status: 200, headers: vec![], body: b"stolen 1\n".to_vec() }
        })
    }))
    .await;
    let addr = serve_tcp(Arc::new(move |req: Req| {
        Box::pin(async move {
            let to = |l: String| Resp { status: 302, headers: vec![("location".into(), l)], body: vec![] };
            match req.path.as_str() {
                "/away" => to(format!("http://{other}/m")),
                "/near" => to("/m".into()),
                "/loop" => to("/loop".into()),
                _ => {
                    assert_eq!(req.headers["x-api-key"], "k");
                    Resp { status: 200, headers: vec![], body: b"own 1\n".to_vec() }
                }
            }
        })
    }))
    .await;
    let scrape = |path: &str, key: &str| {
        let t: ScrapeTarget = serde_json::from_value(json!({"name": "t", "url": format!("http://{addr}{path}"),
            "auth": {"headers": {"X-Api-Key": key}}}))
        .unwrap();
        async { Scraper::new(t).run(LONG).await }
    };
    let r = scrape("/near", "k").await;
    assert_eq!((r.error.as_deref(), value(&r, "own")), (None, Some(1.0)));
    let r = scrape("/away", "k").await;
    assert_eq!((value(&r, "krm.scrape.up"), value(&r, "stolen")), (Some(0.0), None));
    assert!(r.error.as_ref().unwrap().contains("another origin"), "{:?}", r.error);
    assert!(scrape("/loop", "k").await.error.unwrap().contains("too many redirects"));
    // a secret without a value fails this target only, before anything is sent
    let check = json!({"kind": "http", "url": format!("http://{addr}/near"), "headers": {"X-Api-Key": "vault:gone"}});
    let exec = json!({"name": "e", "command": ["never-run"], "env": {"K": "vault:gone"}});
    let exec = serde_json::from_value(exec).unwrap();
    for r in
        [scrape("/near", "vault:gone").await, checker(check).run(LONG).await, krm::custom::exec::run(&exec, LONG).await]
    {
        assert!(r.error.as_ref().unwrap().contains("\"gone\" has no value"), "{:?}", r.error);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn http_and_tcp_checks() {
    let addr = serve_tcp(Arc::new(|req: Req| {
        Box::pin(async move {
            let to =
                |code, to: &str| Resp { status: code, headers: vec![("location".into(), to.into())], body: vec![] };
            match req.path.as_str() {
                "/old" => to(302, "/health"),
                "/loop" => to(302, "/loop"),
                "/away" => to(302, &format!("http://localhost:{}/health", req.query["port"])),
                "/hang" => {
                    tokio::time::sleep(Duration::from_secs(30)).await;
                    Resp::empty(200)
                }
                "/health" if req.method == "GET" => {
                    let key = req.headers.get("x-key").cloned().unwrap_or("none".into());
                    Resp { status: 200, headers: vec![], body: format!("status: ok key={key}").into_bytes() }
                }
                _ => Resp::empty(500),
            }
        })
    }))
    .await;
    let http = |path: &str, extra: Value| {
        let mut o = json!({"kind": "http", "url": format!("http://{addr}{path}"), "headers": {"X-Key": "k1"}});
        o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        checker(o)
    };
    let r = http("/old", json!({"expect_body": "/ok key=k1$/"})).run(LONG).await;
    assert_eq!(r.error, None);
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.status_code")), (Some(1.0), Some(200.0)));
    for m in
        ["krm.check.duration", "krm.check.dns.duration", "krm.check.connect.duration", "krm.check.first_byte.duration"]
    {
        assert!(value(&r, m).unwrap() >= 0.0, "{m}");
    }
    assert!(r.samples.iter().all(|s| s.labels.contains(&("check".into(), "c".into()))));
    // another origin does not get the configured headers
    let r = http(&format!("/away?port={}", addr.port()), json!({"expect_body": "key=none"})).run(LONG).await;
    assert_eq!(r.error, None);

    for (path, extra, needle) in [
        ("/broken", json!({}), "HTTP 500, expected 200-399"),
        ("/old", json!({"follow_redirects": false, "expect_status": "200"}), "HTTP 302"),
        ("/loop", json!({}), "redirects"),
        ("/health", json!({"expect_body": "nope"}), "expected text"),
    ] {
        let r = http(path, extra).run(LONG).await;
        assert!(r.error.as_ref().unwrap().contains(needle), "{path}: {:?}", r.error);
    }
    // the first failure is not a verdict yet (fail_after 2), and one success is
    let mut c = http("/hang", json!({}));
    let r = c.run(Duration::from_millis(300)).await;
    assert!(r.error.unwrap().contains("timed out after 300ms while waiting"));
    assert!(r.samples.iter().all(|s| s.name != "krm.check.up"));
    assert_eq!(value(&c.run(Duration::from_millis(300)).await, "krm.check.up"), Some(0.0));
    c.check.url = Some(format!("http://{addr}/health"));
    assert_eq!(value(&c.run(LONG).await, "krm.check.up"), Some(1.0));

    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut s, _)) = l.accept().await {
            tokio::spawn(async move {
                let mut b = [0; 4];
                if s.read_exact(&mut b).await.is_ok() {
                    let _ = s.write_all(b"+PO").await;
                    let _ = s.write_all(b"NG\r\n").await;
                }
            });
        }
    });
    let tcp = |extra: Value| {
        let mut o = json!({"kind": "tcp", "host": "127.0.0.1", "port": port, "fail_after": 1});
        o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        checker(o)
    };
    assert_eq!(tcp(json!({})).run(LONG).await.error, None);
    assert_eq!(tcp(json!({"send": "PING", "expect": "+PONG"})).run(LONG).await.error, None);
    let r = tcp(json!({"send": "PING", "expect": "nope"})).run(LONG).await;
    assert_eq!((value(&r, "krm.check.up"), r.error.is_some()), (Some(0.0), true));
    let r = tcp(json!({"port": 1})).run(LONG).await;
    assert!(r.error.unwrap().contains("cannot connect to 127.0.0.1:1"));
}

/// A TLS server whose certificate `ca` signed for localhost, valid until `not_after` days from now.
async fn tls_server(ca: &rcgen::Issuer<'_, rcgen::KeyPair>, days: i64) -> SocketAddr {
    use tokio_rustls::rustls::ServerConfig;
    use tokio_rustls::rustls::pki_types::PrivateKeyDer;
    krm::transport::client::install_crypto();
    let key = rcgen::KeyPair::generate().unwrap();
    let mut p = rcgen::CertificateParams::new(vec!["localhost".to_string()]).unwrap();
    let now = time::OffsetDateTime::now_utc();
    p.not_before = now - time::Duration::days(60);
    p.not_after = now + time::Duration::days(days) + time::Duration::hours(12);
    let cert = p.signed_by(&key, ca).unwrap();
    let der = PrivateKeyDer::try_from(key.serialize_der()).unwrap();
    let cfg = ServerConfig::builder().with_no_client_auth().with_single_cert(vec![cert.der().clone()], der).unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(cfg));
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let ok: fake::Handler = Arc::new(|_| Box::pin(async { Resp::json(200, json!({})) }));
    tokio::spawn(async move {
        while let Ok((s, _)) = l.accept().await {
            let (acceptor, ok) = (acceptor.clone(), ok.clone());
            tokio::spawn(async move {
                if let Ok(s) = acceptor.accept(s).await {
                    fake::serve_conn(s, ok);
                }
            });
        }
    });
    addr
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tls_expiry_and_trust() {
    let key = rcgen::KeyPair::generate().unwrap();
    let mut p = rcgen::CertificateParams::new(Vec::<String>::new()).unwrap();
    p.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    p.distinguished_name.push(rcgen::DnType::CommonName, "KRM Test CA");
    let pem = p.self_signed(&key).unwrap().pem();
    let ca = rcgen::Issuer::new(p, key);
    let dir = tmp("tls");
    let ca_file = dir.join("ca.pem");
    std::fs::write(&ca_file, &pem).unwrap();
    let good = tls_server(&ca, 30).await;
    let expired = tls_server(&ca, -3).await;

    let check = |addr: SocketAddr, extra: Value| {
        let mut o =
            json!({"kind": "tls", "host": "localhost", "port": addr.port(), "fail_after": 1, "ca_file": ca_file});
        o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        checker(o)
    };
    let r = check(good, json!({})).run(LONG).await;
    assert_eq!(r.error, None);
    let left = r.samples.iter().find(|s| s.name == "krm.check.tls.days_left").unwrap();
    assert!((30.0..31.0).contains(&left.value), "{}", left.value);
    assert!(left.labels.contains(&("issuer".into(), "KRM Test CA".into())), "{:?}", left.labels);
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.tls.valid")), (Some(1.0), Some(1.0)));
    assert!(value(&r, "krm.check.tls.duration").unwrap() > 0.0);

    let r = check(expired, json!({})).run(LONG).await;
    assert!(r.error.as_ref().unwrap().contains("expired 3 days ago"), "{:?}", r.error);
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.tls.valid")), (Some(0.0), Some(0.0)));
    assert!((-3.0..-2.0).contains(&value(&r, "krm.check.tls.days_left").unwrap()), "still reported");

    // an unknown CA fails unless told to accept it, and the metric says so either way
    let mut unknown = check(good, json!({}));
    unknown.check.ca_file = None;
    let r = unknown.run(LONG).await;
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.tls.valid")), (Some(0.0), Some(0.0)), "{:?}", r.error);
    unknown.check.tls_skip_verify = true;
    let r = unknown.run(LONG).await;
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.tls.valid")), (Some(1.0), Some(0.0)));
    let r = check(good, json!({"sni": "other.example"})).run(LONG).await;
    assert_eq!(value(&r, "krm.check.up"), Some(0.0), "a certificate for another name");

    // a CA file that is renewed while KRM runs is read by the next run
    let stale = dir.join("stale.pem");
    let old = rcgen::KeyPair::generate().unwrap();
    let mut p = rcgen::CertificateParams::new(Vec::<String>::new()).unwrap();
    p.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    std::fs::write(&stale, p.self_signed(&old).unwrap().pem()).unwrap();
    let mut renewed = check(good, json!({"ca_file": stale}));
    let target = json!({"name": "t", "url": format!("https://localhost:{}/", good.port()), "tls": {"ca_file": stale},
        "format": "json", "json_paths": {"v": "$.v"}});
    let mut scraper = Scraper::new(serde_json::from_value(target).unwrap());
    assert!(renewed.run(LONG).await.error.is_some());
    assert!(scraper.run(LONG).await.error.unwrap().contains("could not connect"));
    std::fs::write(&stale, &pem).unwrap();
    assert_eq!(renewed.run(LONG).await.error, None);
    let e = scraper.run(LONG).await.error;
    assert!(!e.as_deref().unwrap_or_default().contains("could not connect"), "{e:?}");

    let url = format!("https://localhost:{}/", good.port());
    let r = checker(json!({"kind": "http", "url": url, "ca_file": ca_file})).run(LONG).await;
    assert_eq!((r.error.as_deref(), value(&r, "krm.check.status_code")), (None, Some(200.0)));
    assert!(value(&r, "krm.check.tls.days_left").unwrap() > 29.0, "https checks report the certificate too");
    let _ = std::fs::remove_dir_all(&dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn dns_and_ping_checks() {
    // answers A queries for *.test with 192.0.2.7 and everything else with NXDOMAIN
    let s = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let server = s.local_addr().unwrap();
    tokio::spawn(async move {
        let mut b = [0u8; 512];
        while let Ok((n, from)) = s.recv_from(&mut b).await {
            let mut end = 12;
            while b[end] != 0 {
                end += b[end] as usize + 1;
            }
            let end = end + 5;
            assert!(n >= end);
            let known = b[..end].windows(5).any(|w| w.eq_ignore_ascii_case(b"\x04test"));
            let mut r = vec![b[0], b[1], 0x81, if known { 0x80 } else { 0x83 }, 0, 1, 0, u8::from(known), 0, 0, 0, 0];
            r.extend_from_slice(&b[12..end]);
            if known {
                r.extend_from_slice(&[0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 7]);
            }
            let _ = s.send_to(&r, from).await;
        }
    });
    let dns = |host: &str, extra: Value| {
        let mut o = json!({"kind": "dns", "host": host, "server": server.to_string(), "fail_after": 1});
        o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        checker(o)
    };
    let r = dns("web.test", json!({"expect": "192.0.2.7"})).run(LONG).await;
    assert_eq!((r.error.as_deref(), value(&r, "krm.check.dns.answers")), (None, Some(1.0)));
    assert!(value(&r, "krm.check.dns.duration").is_some());
    let r = dns("web.test", json!({"expect": "/^10\\./"})).run(LONG).await;
    assert!(r.error.unwrap().contains("got 192.0.2.7"));
    let r = dns("web.example", json!({})).run(LONG).await;
    assert_eq!((value(&r, "krm.check.up"), value(&r, "krm.check.dns.answers")), (Some(0.0), Some(0.0)));

    let r = checker(json!({"kind": "ping", "host": "127.0.0.1", "count": 2})).run(LONG).await;
    match r.error {
        // a kernel that gives this user no ICMP socket: the hint is what we can check
        Some(e) => assert!(e.contains("ping_group_range"), "{e}"),
        None => {
            assert_eq!(value(&r, "krm.check.ping.loss"), Some(0.0));
            let (min, avg, max) = (
                value(&r, "krm.check.ping.rtt.min").unwrap(),
                value(&r, "krm.check.ping.rtt.avg").unwrap(),
                value(&r, "krm.check.ping.rtt.max").unwrap(),
            );
            assert!(min <= avg && avg <= max && max < 5.0);
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Through the agent

struct Agent {
    stop: watch::Sender<bool>,
    task: tokio::task::JoinHandle<Result<(), String>>,
}

impl Agent {
    fn start(b: Bootstrap, dir: &Path) -> Self {
        let opts = Options {
            host: Arc::new(RecordedHost::new(vec![Snapshot::default()])),
            host_name: "host-a".into(),
            buffer_dir: dir.join("buffer"),
            poll_wait_s: Some(1),
            status_interval: Some(Duration::from_millis(500)),
        };
        let (stop, shutdown) = watch::channel(false);
        Self { stop, task: tokio::spawn(agent::run(b, opts, shutdown)) }
    }

    async fn stop(self) {
        self.stop.send(true).unwrap();
        tokio::time::timeout(Duration::from_secs(20), self.task).await.expect("the agent stops").unwrap().unwrap();
    }
}

fn bootstrap(addr: SocketAddr) -> Bootstrap {
    Bootstrap {
        name: Some("web-1".into()),
        endpoint: Some(format!("http://{addr}")),
        allow_insecure: true,
        token: Some("ket_krm_monitor_token_01".into()),
        ..Default::default()
    }
}

/// Only what the test adds, flushed every second.
fn config(collectors: Value) -> Value {
    let mut c = json!({"cpu": {"enabled": false}, "disk": {"enabled": false}, "network": {"enabled": false},
        "memory": {"enabled": false}, "uptime": {"enabled": false}, "temperature": {"enabled": false},
        "fds": {"enabled": false}, "self": {"enabled": false}});
    c.as_object_mut().unwrap().extend(collectors.as_object().unwrap().clone());
    json!({"flush_interval": "1s", "labels": {"dc": "fra1"}, "buffer": {"resend_rate": 50.0}, "collectors": c})
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn text(attrs: &[KeyValue], k: &str) -> Option<String> {
    match attrs.iter().find(|a| a.key == k)?.value.as_ref()?.value.as_ref()? {
        Any::StringValue(s) => Some(s.clone()),
        v => Some(format!("{v:?}")),
    }
}

/// The bodies of the log records Ket accepted, in order.
fn bodies(ket: &FakeKet) -> Vec<String> {
    let st = ket.st();
    let logs = st.accepted.iter().flat_map(|r| &r.batch.logs).flat_map(|l| &l.scope_logs).flat_map(|s| &s.log_records);
    logs.map(|r| match r.body.as_ref().unwrap().value.as_ref().unwrap() {
        Any::StringValue(s) => s.clone(),
        v => panic!("{v:?}"),
    })
    .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn logs_survive_an_outage_and_a_restart() {
    let dir = tmp("logs");
    let log = dir.join("app.log");
    let write = |s: &str| {
        let mut f = std::fs::OpenOptions::new().append(true).create(true).open(&log).unwrap();
        f.write_all(s.as_bytes()).unwrap();
    };
    write("{\"level\":\"error\",\"msg\":\"one\"}\n");
    let ket = FakeKet::new();
    ket.set_config(
        "krv_1",
        config(json!({"logs": {"poll_interval": "100ms", "files": [
            {"name": "app", "paths": [log.to_string_lossy()], "start": "beginning", "parse": "json", "labels": {"team": "a"}}
        ]}})),
    );
    let addr = ket.serve().await;
    let a = Agent::start(bootstrap(addr), &dir);
    wait_for(15, "the first line", || bodies(&ket) == ["one"]).await;
    {
        let st = ket.st();
        let l = st.accepted.iter().flat_map(|r| &r.batch.logs).next().unwrap();
        let res = &l.resource.as_ref().unwrap().attributes;
        assert_eq!(text(res, "ket.krm.monitor").as_deref(), Some("web-1"));
        assert_eq!(text(res, "service.name").as_deref(), Some("krm"));
        assert_eq!((text(res, "host.name").as_deref(), text(res, "dc").as_deref()), (Some("host-a"), Some("fra1")));
        let r = &l.scope_logs[0].log_records[0];
        assert_eq!(r.severity_number, 17);
        assert_eq!(text(&r.attributes, "krm.log").as_deref(), Some("app"));
        assert_eq!(text(&r.attributes, "team").as_deref(), Some("a"));
        assert_eq!(text(&r.attributes, "log.file.path").unwrap(), log.to_string_lossy());
    }

    // an outage: the lines go to the buffer, the agent stops, more lines come, and nothing is lost or sent twice
    ket.st().down = true;
    write("two\n");
    let has_two = |st: &fake::KetState| st.attempts.iter().any(|r| r.batch.logs.len() == 1 && r.batch.seq > 1);
    wait_for(15, "a failed send", || has_two(&ket.st())).await;
    write("three\n");
    tokio::time::sleep(Duration::from_millis(500)).await;
    a.stop().await;
    write("four\n");
    ket.st().down = false;
    let a = Agent::start(bootstrap(addr), &dir);
    wait_for(20, "the rest", || bodies(&ket).len() >= 4).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(bodies(&ket), ["one", "two", "three", "four"]);

    // a config push restarts the source where it was
    ket.set_config(
        "krv_2",
        config(json!({"logs": {"poll_interval": "100ms", "files": [
            {"name": "app", "paths": [log.to_string_lossy()], "start": "beginning"}
        ]}})),
    );
    wait_for(10, "the ack", || ket.st().acks.iter().any(|a| a["version"] == "krv_2")).await;
    write("five\n");
    wait_for(10, "the line after the push", || bodies(&ket).len() >= 5).await;
    assert_eq!(bodies(&ket), ["one", "two", "three", "four", "five"]);
    a.stop().await;
    let _ = std::fs::remove_dir_all(&dir);
}

fn span_json(name: &str) -> Value {
    json!({"resourceSpans": [{"resource": {"attributes": [
        {"key": "service.name", "value": {"stringValue": "shop"}},
        {"key": "ket.krm.monitor", "value": {"stringValue": "forged"}}]},
        "scopeSpans": [{"spans": [{"name": name, "traceId": "0af7651916cd43dd8448eb211c80319c",
            "spanId": "b7ad6b7169203331", "startTimeUnixNano": "1767323045000000000",
            "endTimeUnixNano": "1767323046000000000"}]}]}]})
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_otlp_arrives_after_an_outage() {
    use opentelemetry_proto::tonic::collector::logs::v1::ExportLogsServiceRequest;
    use opentelemetry_proto::tonic::collector::logs::v1::logs_service_client::LogsServiceClient;
    let dir = tmp("otlp");
    let (http, grpc) = (free_port(), free_port());
    let ket = FakeKet::new();
    ket.set_config(
        "krv_1",
        config(json!({
            "otlp_local": {"enabled": true, "http": format!("127.0.0.1:{http}"), "grpc": format!("127.0.0.1:{grpc}"),
                "max_body_bytes": 4096},
            "checks": {"checks": [{"name": "gone", "kind": "tcp", "host": "127.0.0.1", "port": 1, "interval": "1s",
                "fail_after": 1}]}
        })),
    );
    ket.st().down = true;
    let addr = ket.serve().await;
    let a = Agent::start(bootstrap(addr), &dir);
    let client =
        krm::transport::client::http_client(&Bootstrap::default(), &krm::config::Endpoint::Http("x".into())).unwrap();
    let url = format!("http://127.0.0.1:{http}/v1/traces");
    let mut up = false;
    for _ in 0..200 {
        let r = client.post(&url).json(&span_json("first")).send().await;
        up = r.is_ok_and(|r| r.status() == 200);
        if up {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(up, "the receiver took the first request");
    // protobuf with gzip
    let body = serde_json::from_value::<ExportTraceServiceRequest>(span_json("second")).unwrap().encode_to_vec();
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), Default::default());
    gz.write_all(&body).unwrap();
    let r = client.post(&url).header("content-type", "application/x-protobuf").header("content-encoding", "gzip");
    let r = r.body(gz.finish().unwrap()).send().await.unwrap();
    assert_eq!((r.status().as_u16(), r.bytes().await.unwrap().len()), (200, 0));
    // gRPC logs
    let mut c = LogsServiceClient::connect(format!("http://127.0.0.1:{grpc}")).await.unwrap();
    let logs = json!({"resourceLogs": [{"scopeLogs": [{"logRecords": [{"body": {"stringValue": "hi"}}]}]}]});
    c.export(serde_json::from_value::<ExportLogsServiceRequest>(logs).unwrap()).await.unwrap();
    // refusals
    let status = |req: reqwest::RequestBuilder| async { req.send().await.unwrap().status().as_u16() };
    assert_eq!(status(client.post(&url).header("content-type", "application/json").body("{")).await, 400);
    assert_eq!(status(client.post(&url).header("content-type", "text/plain").body("x")).await, 415);
    assert_eq!(status(client.post(&url).json(&span_json(&"x".repeat(5000)))).await, 413);
    assert_eq!(status(client.get(&url)).await, 405);

    wait_for(15, "failed sends", || !ket.st().attempts.is_empty()).await;
    // the outage outlives the agent: what it took is on disk
    a.stop().await;
    ket.st().down = false;
    let a = Agent::start(bootstrap(addr), &dir);
    let forwarded = |s: Signal| -> Vec<Vec<u8>> {
        let st = ket.st();
        let all = st.accepted.iter().flat_map(|r| &r.batch.otlp);
        all.filter(|o| o.signal() == s).map(|o| o.body.clone()).collect()
    };
    wait_for(20, "traces and logs", || !forwarded(Signal::Traces).is_empty() && !forwarded(Signal::Logs).is_empty())
        .await;
    let spans: Vec<_> = forwarded(Signal::Traces)
        .iter()
        .flat_map(|b| ExportTraceServiceRequest::decode(&b[..]).unwrap().resource_spans)
        .collect();
    let mut names: Vec<&str> = spans.iter().map(|r| r.scope_spans[0].spans[0].name.as_str()).collect();
    names.sort_unstable();
    assert_eq!(names, ["first", "second"]);
    for r in &spans {
        let res = &r.resource.as_ref().unwrap().attributes;
        assert_eq!(text(res, "service.name").as_deref(), Some("shop"));
        assert_eq!(text(res, "ket.krm.monitor").as_deref(), Some("web-1"), "a sender cannot pose as another monitor");
        assert_eq!((text(res, "host.name").as_deref(), text(res, "dc").as_deref()), (Some("host-a"), Some("fra1")));
        assert_eq!(res.iter().filter(|a| a.key == "ket.krm.monitor").count(), 1);
    }
    assert!(ket.st().accepted.iter().all(|r| r.batch.otlp.is_empty() || r.batch.points.is_empty()));

    // the failing check is in the status report, and does not make the collector fail
    let turned = |s: &Value| s["inventory"]["checks"][0]["up"] == false;
    wait_for(15, "the check in the status", || ket.st().statuses.iter().any(turned)).await;
    let s = ket.st().statuses.iter().rfind(|s| turned(s)).unwrap().clone();
    assert_eq!(
        (&s["inventory"]["checks"][0]["name"], &s["inventory"]["checks"][0]["kind"]),
        (&json!("gone"), &json!("tcp"))
    );
    assert!(s["inventory"]["checks"][0]["error"].as_str().unwrap().contains("connect"));
    assert_eq!(s["collectors"]["checks"]["state"], "ok");
    a.stop().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// Standalone with an OTLP collector: what the receiver takes goes there too.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_otlp_goes_to_the_configured_collector() {
    let dir = tmp("otlp-col");
    let port = free_port();
    let col = FakeCollector::default();
    let addr = col.serve_http().await;
    let mut c = config(json!({"otlp_local": {"enabled": true, "http": format!("127.0.0.1:{port}")}}));
    c["transport"] = json!({"mode": "otlp", "otlp": {"endpoint": format!("http://{addr}")}});
    let b = Bootstrap::parse(&format!(
        "name = \"edge\"\n[standalone]\n{}",
        toml::to_string(&c).unwrap().replace("\n[", "\n[standalone.")
    ))
    .unwrap();
    let a = Agent::start(b, &dir);
    let client =
        krm::transport::client::http_client(&Bootstrap::default(), &krm::config::Endpoint::Http("x".into())).unwrap();
    let url = format!("http://127.0.0.1:{port}/v1/traces");
    wait_for(10, "the port", || std::net::TcpStream::connect(("127.0.0.1", port)).is_ok()).await;
    assert_eq!(client.post(&url).json(&span_json("x")).send().await.unwrap().status(), 200);
    wait_for(10, "the collector", || !col.state.lock().unwrap().other.is_empty()).await;
    let (path, body) = col.state.lock().unwrap().other[0].clone();
    assert_eq!(path, "/v1/traces");
    let m = ExportTraceServiceRequest::decode(&body[..]).unwrap();
    assert_eq!(
        text(&m.resource_spans[0].resource.as_ref().unwrap().attributes, "ket.krm.monitor").as_deref(),
        Some("edge")
    );
    a.stop().await;
    let _ = std::fs::remove_dir_all(&dir);
}

/// journalctl as a script that checks how it was called: the first run starts at the end, the next after the cursor.
#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn journald_resumes_after_its_cursor() {
    use std::os::unix::fs::PermissionsExt;

    use krm::logs::positions::Positions;
    use krm::logs::{Out, journald};
    use krm::transport::Extra;
    let dir = tmp("journal");
    let program = dir.join("journalctl");
    std::fs::write(
        &program,
        "#!/bin/sh\ncase \"$*\" in *--after-cursor=c1*) c=c2;; *--lines=0*) c=c1;; *) echo \"$*\" >&2; exit 1;; esac\n\
         echo \"{\\\"__CURSOR\\\":\\\"$c\\\",\\\"MESSAGE\\\":\\\"m $c\\\",\\\"PRIORITY\\\":\\\"4\\\"}\"\nexec sleep 30\n",
    )
    .unwrap();
    std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
    for want in ["m c1", "m c2"] {
        let (tx, mut rx) = tokio::sync::mpsc::channel(4);
        let (stop, stopped) = watch::channel(false);
        let out = Out {
            name: "journald".into(),
            labels: vec![],
            resource: vec![],
            stats: Arc::new(Stats::default()),
            positions: Positions::open(&dir),
            tx,
            stop: stopped,
        };
        let task = tokio::spawn(journald::run(program.clone(), Default::default(), None, out));
        let got = tokio::time::timeout(Duration::from_secs(10), rx.recv()).await.unwrap().unwrap();
        let Extra::Logs { logs, commit, .. } = got else { panic!() };
        let r = &logs.unwrap().scope_logs[0].log_records[0];
        assert_eq!(r.body.as_ref().unwrap().value, Some(Any::StringValue(want.into())));
        assert_eq!(r.severity_number, 13);
        Positions::commit(vec![commit.unwrap()]);
        stop.send(true).unwrap();
        tokio::time::timeout(Duration::from_secs(5), task).await.unwrap().unwrap();
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// The Application channel exists on every Windows machine and its events can be read by everyone.
#[cfg(windows)]
#[test]
fn windows_events_and_the_bookmark() {
    use krm::logs::winevent::api;
    let cfg = serde_json::from_value(json!({"channels": ["Application"], "start": "beginning"})).unwrap();
    let read = |bookmark: Option<&str>| {
        let (tx, mut rx) = tokio::sync::mpsc::channel(1);
        let stop = std::sync::atomic::AtomicBool::new(false);
        std::thread::scope(|s| {
            let t = s.spawn(|| api::read(&cfg, bookmark, &stop, &tx));
            let b = rx.blocking_recv();
            stop.store(true, std::sync::atomic::Ordering::Relaxed);
            drop(rx);
            t.join().unwrap().unwrap();
            b.unwrap()
        })
    };
    let id = |r: &opentelemetry_proto::tonic::logs::v1::LogRecord| text(&r.attributes, "winlog.record_id").unwrap();
    let first = read(None);
    assert!(first.records.iter().all(|r| text(&r.attributes, "winlog.channel").as_deref() == Some("Application")));
    let next = read(Some(&first.bookmark));
    assert!(!first.records.iter().any(|r| id(r) == id(&next.records[0])), "it goes on after the bookmark");

    let gone = serde_json::from_value(json!({"channels": ["No-Such-Channel"]})).unwrap();
    let (tx, _rx) = tokio::sync::mpsc::channel(1);
    let e = api::read(&gone, None, &Default::default(), &tx).unwrap_err();
    assert!(e.contains("wevtutil el"), "{e}");
}
