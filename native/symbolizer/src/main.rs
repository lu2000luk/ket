//! `ket-symbolizer --socket <path> [--threads N] [--allow <dir>]... [--cache-bytes N] [--boot <nonce>]`
//!
//! HTTP/1.1 with JSON bodies on a unix socket (06 §2.5.3): `GET /health`, `POST /v1/symbolicate`,
//! `POST /v1/process-artifact`. Started and restarted by the server under MuonTrap (`Ket.Crashes.Symbolizer`).
#![forbid(unsafe_code)]

use std::io::Read;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, mpsc};
use std::thread;

use ket_symbolizer::{Failure, ProcessRequest, SymbolicateRequest, Symbolizer};
use serde_json::{Value, json};
use tiny_http::{Header, Method, Request, Response, Server};

// a request is a JSON description of paths and frames, never file contents
const MAX_BODY: u64 = 8 * 1024 * 1024;

struct Args {
    socket: PathBuf,
    threads: usize,
    allow: Vec<PathBuf>,
    cache_bytes: usize,
    boot: String,
}

fn args() -> Result<Args, String> {
    let mut a = Args {
        socket: PathBuf::new(),
        threads: std::env::var("KET_SYMBOLIZER_THREADS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(2),
        allow: Vec::new(),
        cache_bytes: 256 * 1024 * 1024,
        boot: String::new(),
    };
    let mut it = std::env::args().skip(1);
    while let Some(flag) = it.next() {
        let mut value = || it.next().ok_or(format!("{flag} needs a value"));
        match flag.as_str() {
            "--socket" => a.socket = PathBuf::from(value()?),
            "--threads" => a.threads = value()?.parse().map_err(|_| "--threads: a number")?,
            "--allow" => a.allow.push(PathBuf::from(value()?)),
            "--cache-bytes" => {
                a.cache_bytes = value()?.parse().map_err(|_| "--cache-bytes: a number")?
            }
            "--boot" => a.boot = value()?,
            "--version" => {
                println!("ket-symbolizer {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0)
            }
            other => return Err(format!("unknown argument {other}")),
        }
    }
    if a.socket.as_os_str().is_empty() {
        return Err("--socket is required".into());
    }
    a.threads = a.threads.clamp(1, 256);
    Ok(a)
}

fn main() {
    let args = args().unwrap_or_else(|e| {
        eprintln!("ket-symbolizer: {e}");
        std::process::exit(2)
    });
    let _ = std::fs::remove_file(&args.socket);
    let server = Arc::new(Server::http_unix(&args.socket).unwrap_or_else(|e| {
        eprintln!(
            "ket-symbolizer: cannot listen on {}: {e}",
            args.socket.display()
        );
        std::process::exit(1)
    }));
    let state = Arc::new(Symbolizer::new(args.allow, args.cache_bytes));
    let boot = Arc::new(args.boot);
    eprintln!(
        "ket-symbolizer {} listening on {} ({} threads)",
        env!("CARGO_PKG_VERSION"),
        args.socket.display(),
        args.threads
    );

    // one thread accepts and answers /health itself, so busy workers (a long process-artifact) never starve the
    // supervisor's health check into a restart; everything else goes to the worker pool
    let (tx, rx) = mpsc::channel::<Request>();
    let rx = Arc::new(Mutex::new(rx));
    let workers: Vec<_> = (0..args.threads)
        .map(|_| {
            let (rx, state, boot) = (rx.clone(), state.clone(), boot.clone());
            thread::spawn(move || {
                loop {
                    let next = rx.lock().unwrap_or_else(|p| p.into_inner()).recv();
                    match next {
                        Ok(rq) => serve(rq, &state, &boot),
                        Err(_) => break,
                    }
                }
            })
        })
        .collect();
    while let Ok(rq) = server.recv() {
        if *rq.method() == Method::Get && rq.url() == "/health" {
            serve(rq, &state, &boot);
        } else if tx.send(rq).is_err() {
            break;
        }
    }
    drop(tx);
    for w in workers {
        let _ = w.join();
    }
}

fn serve(mut rq: Request, state: &Symbolizer, boot: &str) {
    let (status, body) = match catch_unwind(AssertUnwindSafe(|| route(&mut rq, state, boot))) {
        Ok(Ok(v)) => (200, v),
        Ok(Err(f)) => (f.status, f.body()),
        Err(_) => (
            500,
            json!({"error": {"code": "internal", "message": "the request panicked"}}),
        ),
    };
    let header = Header::from_bytes("content-type", "application/json").expect("static header");
    let resp = Response::from_string(body.to_string())
        .with_status_code(status)
        .with_header(header);
    let _ = rq.respond(resp);
}

fn route(rq: &mut Request, state: &Symbolizer, boot: &str) -> Result<Value, Failure> {
    match (rq.method(), rq.url()) {
        (Method::Get, "/health") => Ok(
            json!({"status": "ok", "version": env!("CARGO_PKG_VERSION"), "boot": boot,
                      "cache_format": ket_symbolizer::CACHE_FORMAT}),
        ),
        (Method::Post, "/v1/symbolicate") => {
            let req: SymbolicateRequest = body(rq)?;
            Ok(serde_json::to_value(state.symbolicate(&req)?).expect("serializable"))
        }
        (Method::Post, "/v1/process-artifact") => {
            let req: ProcessRequest = body(rq)?;
            Ok(serde_json::to_value(state.process_artifact(&req)?).expect("serializable"))
        }
        _ => Err(Failure {
            status: 404,
            code: "not_found",
            message: "no such route".into(),
        }),
    }
}

fn body<T: serde::de::DeserializeOwned>(rq: &mut Request) -> Result<T, Failure> {
    let mut buf = Vec::new();
    rq.as_reader()
        .take(MAX_BODY + 1)
        .read_to_end(&mut buf)
        .map_err(|e| Failure {
            status: 400,
            code: "bad_request",
            message: e.to_string(),
        })?;
    if buf.len() as u64 > MAX_BODY {
        return Err(Failure {
            status: 413,
            code: "too_large",
            message: "request body over 8 MiB".into(),
        });
    }
    serde_json::from_slice(&buf).map_err(|e| Failure {
        status: 400,
        code: "bad_request",
        message: e.to_string(),
    })
}
