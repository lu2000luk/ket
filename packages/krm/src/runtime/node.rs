//! Node.js over the inspector (26 §6.2): `Runtime.getHeapUsage`, then `Runtime.evaluate` of one fixed expression that
//! only reads. Recorded against Node.js 26; `includeCommandLineAPI` gives the expression `require` in every release.

use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

use super::Reading;
use crate::collect::CollectError;

/// Largest inspector message read.
const MAX_MESSAGE: usize = 4 << 20;

/// Reads heap spaces, memory, event loop utilization and active resources. Changes nothing in the process.
const READ: &str = "(()=>{const p=process,m=p.memoryUsage(),\
s=require('v8').getHeapSpaceStatistics().map(s=>[s.space_name,s.space_size,s.space_used_size]),\
u=require('perf_hooks').performance.eventLoopUtilization(),\
r=p.getActiveResourcesInfo?p.getActiveResourcesInfo():[];let d=null;/*delay*/\
return JSON.stringify({pid:p.pid,used:m.heapUsed,external:m.external,spaces:s,idle:u.idle,active:u.active,\
resources:r,delay:d})})()";

/// With `event_loop_delay`: a delay histogram kept in the process, read and reset every time.
const DELAY: &str = "const k=Symbol.for('ket.krm.eventloop');let h=globalThis[k];\
if(!h){h=require('perf_hooks').monitorEventLoopDelay({resolution:10});h.enable();\
Object.defineProperty(globalThis,k,{value:h,configurable:true})}\
else if(h.count>0){d=[h.percentile(50),h.percentile(99),h.mean,h.max];h.reset()}";

pub fn expression(event_loop_delay: bool) -> String {
    READ.replace("/*delay*/", if event_loop_delay { DELAY } else { "" })
}

/// Idle and active event loop time of the previous read, in ms.
pub type Loop = Option<(f64, f64)>;

fn failed(e: impl std::fmt::Display) -> CollectError {
    CollectError::Failed(format!("inspector: {e}"))
}

/// Reads the process behind the inspector at `addr` (`host:port`). `expect` is the pid it must have.
pub async fn inspector(
    addr: &str,
    expect: Option<u32>,
    event_loop_delay: bool,
    prev: &mut Loop,
) -> Result<Reading, CollectError> {
    let path = target_path(addr).await?;
    let mut ws = connect(addr, &path).await?;
    let heap = call(&mut ws, 1, "Runtime.getHeapUsage", json!({})).await?;
    let params = json!({
        "expression": expression(event_loop_delay),
        "includeCommandLineAPI": true,
        "returnByValue": true,
        "silent": true,
    });
    let answer = call(&mut ws, 2, "Runtime.evaluate", params).await?;
    let _ = send(&mut ws, 8, &[]).await;
    if let Some(e) = answer.get("exceptionDetails") {
        return Err(failed(e["exception"]["description"].as_str().unwrap_or("the read expression failed")));
    }
    let v: Value =
        serde_json::from_str(answer["result"]["value"].as_str().unwrap_or_default()).map_err(|_| failed("no value"))?;
    if let (Some(want), Some(got)) = (expect, v["pid"].as_u64())
        && u64::from(want) != got
    {
        return Err(failed(format!(
            "{addr} belongs to process {got}, not {want}: give each process its own --inspect port"
        )));
    }
    Ok(from_inspector(&heap, &v, prev))
}

pub fn from_inspector(heap: &Value, v: &Value, prev: &mut Loop) -> Reading {
    let mut r = Reading::default();
    r.opt("krm.runtime.memory.heap", &[], heap["usedSize"].as_f64().or_else(|| v["used"].as_f64()));
    for s in v["spaces"].as_array().into_iter().flatten() {
        let label = [("v8js.heap.space.name", space_name(s[0].as_str().unwrap_or("unknown")))];
        r.opt("v8js.memory.heap.limit", &label, s[1].as_f64());
        r.opt("v8js.memory.heap.used", &label, s[2].as_f64());
    }
    r.opt("nodejs.memory.external", &[], v["external"].as_f64());
    if let (Some(idle), Some(active)) = (v["idle"].as_f64(), v["active"].as_f64()) {
        // totals since the process started; after a restart they begin again
        let (i, a) = prev.filter(|(i, a)| *i <= idle && *a <= active).unwrap_or((0.0, 0.0));
        let (di, da) = (idle - i, active - a);
        if di + da > 0.0 {
            r.push("nodejs.eventloop.utilization", &[], da / (di + da));
        }
        *prev = Some((idle, active));
    }
    if let Some(list) = v["resources"].as_array() {
        let names: Vec<&str> = list.iter().filter_map(Value::as_str).collect();
        let request = |n: &str| {
            n.contains("Req") || matches!(n, "WriteWrap" | "ShutdownWrap" | "TCPConnectWrap" | "PipeConnectWrap")
        };
        let timer = |n: &str| matches!(n, "Timeout" | "Immediate");
        r.push("nodejs.active_requests", &[], names.iter().filter(|n| request(n)).count() as f64);
        r.push("nodejs.active_handles", &[], names.iter().filter(|n| !request(n) && !timer(n)).count() as f64);
    }
    if let Some(d) = v["delay"].as_array() {
        for (metric, ns) in [
            "nodejs.eventloop.delay.p50",
            "nodejs.eventloop.delay.p99",
            "nodejs.eventloop.delay.mean",
            "nodejs.eventloop.delay.max",
        ]
        .into_iter()
        .zip(d)
        {
            r.opt(metric, &[], ns.as_f64().map(|v| v / 1e9));
        }
    }
    r
}

/// prom-client leaves out the `_space` suffix; so does KRM, so both ways give the same series.
fn space_name(s: &str) -> &str {
    s.strip_suffix("_space").unwrap_or(s)
}

/// `/json/list`: the WebSocket path of the first target.
async fn target_path(addr: &str) -> Result<String, CollectError> {
    let mut s = TcpStream::connect(addr).await.map_err(|e| {
        CollectError::Unavailable(format!(
            "no inspector at {addr} ({e}): start node with --inspect, or set options.allow_inspector_signal"
        ))
    })?;
    let req = format!("GET /json/list HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    s.write_all(req.as_bytes()).await.map_err(failed)?;
    let mut body = Vec::new();
    // the inspector may keep the connection open: stop at the end of the JSON
    let mut buf = [0u8; 4096];
    while body.len() < MAX_MESSAGE {
        let n = s.read(&mut buf).await.map_err(failed)?;
        body.extend_from_slice(&buf[..n]);
        let text = String::from_utf8_lossy(&body);
        let json = text.split_once("\r\n\r\n").map(|(_, b)| b.trim());
        if let Some(v) = json.and_then(|j| serde_json::from_str::<Value>(j).ok()) {
            let url = v[0]["webSocketDebuggerUrl"]
                .as_str()
                .ok_or_else(|| failed("another debugger is attached: only Node.js 8 and older allow one, close it"))?;
            let path = url.splitn(4, '/').nth(3).unwrap_or("");
            return Ok(format!("/{path}"));
        }
        if n == 0 {
            break;
        }
    }
    Err(failed(format!("{addr} is not a Node.js inspector")))
}

/// Opens the WebSocket (RFC 6455).
async fn connect(addr: &str, path: &str) -> Result<TcpStream, CollectError> {
    let mut s = TcpStream::connect(addr).await.map_err(failed)?;
    let req = format!(
        "GET {path} HTTP/1.1\r\nHost: {addr}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\
         Sec-WebSocket-Key: S1JNIGluc3BlY3RvciByZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
    );
    s.write_all(req.as_bytes()).await.map_err(failed)?;
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        if head.len() > 8192 {
            return Err(failed("the WebSocket answer is too long"));
        }
        head.push(s.read_u8().await.map_err(failed)?);
    }
    if !head.starts_with(b"HTTP/1.1 101") {
        return Err(failed("the WebSocket was refused"));
    }
    Ok(s)
}

/// One client frame. The mask only exists to confuse proxies; there is none here, so it is fixed.
async fn send(s: &mut (impl AsyncWrite + Unpin), opcode: u8, payload: &[u8]) -> std::io::Result<()> {
    const MASK: [u8; 4] = [0x4b, 0x52, 0x4d, 0x21];
    let mut f = vec![0x80 | opcode];
    match payload.len() {
        n @ 0..=125 => f.push(0x80 | n as u8),
        n @ 126..=65535 => {
            f.push(0x80 | 126);
            f.extend((n as u16).to_be_bytes());
        }
        n => {
            f.push(0x80 | 127);
            f.extend((n as u64).to_be_bytes());
        }
    }
    f.extend(MASK);
    f.extend(payload.iter().zip(MASK.iter().cycle()).map(|(b, m)| b ^ m));
    s.write_all(&f).await
}

/// The next whole text message; answers pings on the way.
async fn receive(s: &mut (impl AsyncRead + AsyncWrite + Unpin)) -> Result<Vec<u8>, CollectError> {
    let mut msg = Vec::new();
    loop {
        let (a, b) = (s.read_u8().await.map_err(failed)?, s.read_u8().await.map_err(failed)?);
        let len = match b & 0x7f {
            126 => u64::from(s.read_u16().await.map_err(failed)?),
            127 => s.read_u64().await.map_err(failed)?,
            n => u64::from(n),
        };
        if b & 0x80 != 0 || len > MAX_MESSAGE as u64 || msg.len() + len as usize > MAX_MESSAGE {
            return Err(failed("bad WebSocket frame"));
        }
        let mut data = vec![0; len as usize];
        s.read_exact(&mut data).await.map_err(failed)?;
        match a & 0x0f {
            0..=2 => msg.extend(data),
            8 => return Err(failed("the process closed the connection")),
            9 => {
                send(s, 10, &data).await.map_err(failed)?;
                continue;
            }
            _ => continue,
        }
        if a & 0x80 != 0 {
            return Ok(msg);
        }
    }
}

async fn call(s: &mut TcpStream, id: u32, method: &str, params: Value) -> Result<Value, CollectError> {
    let req = json!({"id": id, "method": method, "params": params}).to_string();
    send(s, 1, req.as_bytes()).await.map_err(failed)?;
    loop {
        let v: Value = serde_json::from_slice(&receive(s).await?).map_err(failed)?;
        // events have no id
        if v["id"] == id {
            if let Some(e) = v.get("error") {
                return Err(failed(e["message"].as_str().unwrap_or("the call failed")));
            }
            return Ok(v["result"].clone());
        }
    }
}

/// Asks a Node.js process to open its inspector (`allow_inspector_signal`). The caller made sure it is Node.js:
/// `SIGUSR1` ends most other programs.
#[cfg(unix)]
pub fn open_inspector(pid: u32) -> Result<(), CollectError> {
    let pid = libc::pid_t::try_from(pid).map_err(failed)?;
    // SAFETY: kill has no memory preconditions.
    if unsafe { libc::kill(pid, libc::SIGUSR1) } == 0 {
        return Ok(());
    }
    Err(CollectError::PermissionDenied(format!(
        "cannot signal process {pid} ({}): run krm as its user, or as root (`krm service install --run-as root`)",
        std::io::Error::last_os_error()
    )))
}

#[cfg(not(unix))]
pub fn open_inspector(_: u32) -> Result<(), CollectError> {
    Err(CollectError::Unavailable("Windows has no SIGUSR1: start node with --inspect".into()))
}
