//! PHP-FPM's status page as JSON, over HTTP or by asking the pool itself over FastCGI (26 §6.2). `?full` is never
//! asked for: it lists the URL of every running request.

use serde_json::Value;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use super::{Reading, http};
use crate::collect::CollectError;
use crate::config::runtimes::RuntimeTarget;

/// Largest FastCGI answer read.
const MAX_BODY: usize = 1 << 20;

fn failed(e: impl std::fmt::Display) -> CollectError {
    CollectError::Failed(format!("PHP-FPM: {e}"))
}

pub async fn status(t: &RuntimeTarget, client: Option<&http::Client>) -> Result<Reading, CollectError> {
    let endpoint = t.endpoint.as_deref().unwrap_or_default();
    let path = &t.options.status_path;
    let body = if let Some(addr) = endpoint.strip_prefix("fcgi://") {
        let (addr, path) = match addr.split_once('/') {
            Some((a, p)) if !p.is_empty() => (a, format!("/{p}")),
            _ => (addr.trim_end_matches('/'), path.clone()),
        };
        let addr = if addr.contains(':') { addr.to_string() } else { format!("{addr}:9000") };
        let s = tokio::net::TcpStream::connect(&addr).await.map_err(|e| unreachable(&addr, &e))?;
        fastcgi(s, &path).await?
    } else if let Some(sock) = endpoint.strip_prefix("unix://") {
        #[cfg(unix)]
        {
            let s = tokio::net::UnixStream::connect(sock).await.map_err(|e| unreachable(sock, &e))?;
            fastcgi(s, path).await?
        }
        #[cfg(not(unix))]
        return Err(CollectError::Unavailable(format!("{sock}: Unix sockets are not available on Windows")));
    } else {
        let client = client.ok_or_else(|| failed("no endpoint"))?;
        let mut url = client.url(path);
        url.set_query(Some("json"));
        client.get(url, "application/json").await?
    };
    let v = serde_json::from_slice(&body).map_err(|_| {
        failed(format!("no status JSON: set pm.status_path = {path} in the pool, or options.status_path here"))
    })?;
    from_status(&v)
}

fn unreachable(at: &str, e: &std::io::Error) -> CollectError {
    if e.kind() == std::io::ErrorKind::PermissionDenied {
        return CollectError::PermissionDenied(format!(
            "cannot open {at}: add the krm user to the pool's listen.group"
        ));
    }
    CollectError::Unavailable(format!("cannot connect to PHP-FPM at {at} ({e}): check the pool's listen setting"))
}

pub fn from_status(v: &Value) -> Result<Reading, CollectError> {
    let mut r = Reading::default();
    let pool = v["pool"].as_str().unwrap_or("www");
    for (state, k) in [("active", "active processes"), ("idle", "idle processes")] {
        r.opt("php.fpm.processes", &[("pool", pool), ("state", state)], v[k].as_f64());
    }
    for (metric, k) in [
        ("php.fpm.processes.max_active", "max active processes"),
        ("php.fpm.listen_queue", "listen queue"),
        ("php.fpm.listen_queue.max", "max listen queue"),
        ("php.fpm.listen_queue.limit", "listen queue len"),
        ("php.fpm.accepted_connections", "accepted conn"),
        ("php.fpm.max_children_reached", "max children reached"),
        ("php.fpm.slow_requests", "slow requests"),
        ("php.fpm.uptime", "start since"),
        ("php.fpm.memory.peak", "memory peak"),
    ] {
        r.opt(metric, &[("pool", pool)], v[k].as_f64());
    }
    r.non_empty("PHP-FPM answered without status fields: check the endpoint's path")
}

/// One FastCGI record (version 1, request 1).
fn record(kind: u8, body: &[u8]) -> Vec<u8> {
    let mut r = vec![1, kind, 0, 1];
    r.extend((body.len() as u16).to_be_bytes());
    r.extend([0, 0]);
    r.extend(body);
    r
}

/// A responder request for `path` with the query `json`, and its answer without the headers.
pub async fn fastcgi(mut s: impl AsyncRead + AsyncWrite + Unpin, path: &str) -> Result<Vec<u8>, CollectError> {
    const BEGIN: u8 = 1;
    const END: u8 = 3;
    const PARAMS: u8 = 4;
    const STDIN: u8 = 5;
    const STDOUT: u8 = 6;
    let mut params = Vec::new();
    for (k, v) in [
        ("REQUEST_METHOD", "GET"),
        ("SCRIPT_NAME", path),
        ("SCRIPT_FILENAME", path),
        ("REQUEST_URI", path),
        ("QUERY_STRING", "json"),
        ("SERVER_PROTOCOL", "HTTP/1.1"),
        ("GATEWAY_INTERFACE", "CGI/1.1"),
        ("REMOTE_ADDR", "127.0.0.1"),
    ] {
        for n in [k.len(), v.len()] {
            if n < 128 { params.push(n as u8) } else { params.extend((n as u32 | 1 << 31).to_be_bytes()) }
        }
        params.extend(k.as_bytes());
        params.extend(v.as_bytes());
    }
    // role 1 (responder), close the connection after the answer
    let mut req = record(BEGIN, &[0, 1, 0, 0, 0, 0, 0, 0]);
    req.extend(record(PARAMS, &params));
    req.extend(record(PARAMS, &[]));
    req.extend(record(STDIN, &[]));
    s.write_all(&req).await.map_err(failed)?;

    let mut out = Vec::new();
    loop {
        let mut head = [0u8; 8];
        s.read_exact(&mut head).await.map_err(|e| failed(format!("the pool closed the connection: {e}")))?;
        let len = usize::from(u16::from_be_bytes([head[4], head[5]]));
        let mut body = vec![0; len + usize::from(head[6])];
        s.read_exact(&mut body).await.map_err(failed)?;
        match head[1] {
            STDOUT => out.extend(&body[..len]),
            END => break,
            _ => {}
        }
        if out.len() > MAX_BODY {
            return Err(failed("the answer is too long"));
        }
    }
    let split = out.windows(4).position(|w| w == b"\r\n\r\n").ok_or_else(|| failed("no CGI headers"))?;
    let head = String::from_utf8_lossy(&out[..split]).into_owned();
    if let Some(code) =
        head.lines().find_map(|l| l.strip_prefix("Status:")).map(str::trim).filter(|c| !c.starts_with("200"))
    {
        return Err(CollectError::Unavailable(format!(
            "PHP-FPM answered {code} for {path}: set pm.status_path = {path} in the pool, or options.status_path here"
        )));
    }
    Ok(out.split_off(split + 4))
}
