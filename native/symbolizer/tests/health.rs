//! /health must answer while every worker is busy (review e86 #1): with one worker stuck on a request whose body
//! never arrives, a health check on another connection still gets its answer.
#![cfg(unix)]
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::process::{Child, Command};
use std::time::{Duration, Instant};

struct Kill(Child);
impl Drop for Kill {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn health_answers_while_all_workers_are_busy() {
    let dir = std::env::temp_dir().join(format!("ket-symbolizer-health-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let sock = dir.join("s.sock");
    let _child = Kill(
        Command::new(env!("CARGO_BIN_EXE_ket-symbolizer"))
            .args(["--socket", sock.to_str().unwrap(), "--threads", "1"])
            .spawn()
            .unwrap(),
    );
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut busy = loop {
        match UnixStream::connect(&sock) {
            Ok(s) => break s,
            Err(_) if Instant::now() < deadline => std::thread::yield_now(),
            Err(e) => panic!("sidecar did not listen: {e}"),
        }
    };
    // the only worker now blocks reading a body that never comes
    busy.write_all(b"POST /v1/symbolicate HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{")
        .unwrap();

    let mut health = UnixStream::connect(&sock).unwrap();
    health
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    health
        .write_all(b"GET /health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        .unwrap();
    let mut out = String::new();
    health.read_to_string(&mut out).expect("health answered");
    assert!(out.starts_with("HTTP/1.1 200"), "{out}");
    assert!(out.contains("\"status\":\"ok\""), "{out}");
    drop(busy);
}
