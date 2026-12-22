//! BEAM distribution attach (26 §6.2, opt-in): KRM joins the node's distribution as a hidden node and asks `rex`, the
//! node's `rpc` server, for a fixed set of read-only BIFs. [`Call`] is the only thing that builds a request, so nothing
//! else can be asked. Checked against OTP 29.

use std::collections::BTreeMap;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use erl_dist::epmd::EpmdClient;
use erl_dist::handshake::{ClientSideHandshake, HandshakeError};
use erl_dist::message::{Message, Receiver, Sender, channel};
use erl_dist::node::{Creation, LocalNode, NodeName};
use erl_dist::term::{Atom, FixInteger, List, Pid, Reference, Term, Tuple};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpStream;

use super::Reading;
use super::http::unresolved;
use crate::collect::CollectError;
use crate::config::runtimes::RuntimeOptions;

/// Tables are listed again this often; between, only the largest ones are asked for.
const ETS_SCAN: Duration = Duration::from_secs(60);
/// Most tables one scan asks about.
const ETS_MAX: usize = 10_000;
/// Requests sent before their answers are read.
const PIPELINE: usize = 64;
/// ETS and GC count in words; every platform KRM and current OTP share has 64-bit ones.
const WORD: f64 = 8.0;

const STATISTICS: &[&str] = &["run_queue_lengths", "reductions", "garbage_collection", "io"];
const SYSTEM_INFO: &[&str] = &[
    "schedulers_online",
    "process_count",
    "process_limit",
    "port_count",
    "port_limit",
    "atom_count",
    "atom_limit",
    "ets_count",
    "ets_limit",
];

/// Everything KRM may ask a node.
#[derive(Debug, Clone)]
enum Call {
    /// `erlang:statistics/1`
    Statistics(&'static str),
    /// `erlang:memory/0`
    Memory,
    /// `erlang:system_info/1`
    SystemInfo(&'static str),
    /// `ets:all/0`
    EtsAll,
    /// `ets:info/2`: `memory` or `name`
    EtsInfo(Term, &'static str),
    /// `erlang:system_flag(scheduler_wall_time, true)`, only with `allow_scheduler_wall_time`
    WallTimeOn,
}

impl Call {
    fn mfa(self) -> (&'static str, &'static str, Vec<Term>) {
        let atom = |s: &str| Term::from(Atom::from(s));
        match self {
            Call::Statistics(k) => ("erlang", "statistics", vec![atom(k)]),
            Call::Memory => ("erlang", "memory", vec![]),
            Call::SystemInfo(k) => ("erlang", "system_info", vec![atom(k)]),
            Call::EtsAll => ("ets", "all", vec![]),
            Call::EtsInfo(table, k) => ("ets", "info", vec![table, atom(k)]),
            Call::WallTimeOn => ("erlang", "system_flag", vec![atom("scheduler_wall_time"), atom("true")]),
        }
    }
}

/// Tokio's TCP stream under the I/O traits `erl_dist` uses, shared by its reading and writing half. One task uses
/// both, so the lock never waits.
#[derive(Clone)]
struct Io(Arc<Mutex<TcpStream>>);

impl Io {
    fn with<R>(&self, f: impl FnOnce(Pin<&mut TcpStream>) -> R) -> R {
        f(Pin::new(&mut *self.0.lock().unwrap_or_else(|p| p.into_inner())))
    }
}

impl futures_io::AsyncRead for Io {
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut [u8]) -> Poll<io::Result<usize>> {
        let mut buf = ReadBuf::new(buf);
        self.with(|s| s.poll_read(cx, &mut buf)).map_ok(|()| buf.filled().len())
    }
}

impl futures_io::AsyncWrite for Io {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        self.with(|s| s.poll_write(cx, buf))
    }
    fn poll_flush(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.with(|s| s.poll_flush(cx))
    }
    fn poll_close(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        self.with(|s| s.poll_shutdown(cx))
    }
}

struct Conn {
    tx: Sender<Io>,
    rx: Receiver<Io>,
    me: Pid,
    next: u32,
}

fn failed(e: impl std::fmt::Display) -> CollectError {
    CollectError::Failed(format!("BEAM node: {e}"))
}

async fn dial(host: &str, port: u16, what: &str, hint: &str) -> Result<Io, CollectError> {
    let s = TcpStream::connect((host, port))
        .await
        .map_err(|e| CollectError::Unavailable(format!("cannot connect to {what} at {host}:{port} ({e}): {hint}")))?;
    let _ = s.set_nodelay(true);
    Ok(Io(Arc::new(Mutex::new(s))))
}

impl Conn {
    async fn open(o: &RuntimeOptions, name: &str) -> Result<Self, CollectError> {
        let (Some(node), Some(cookie)) = (&o.node, &o.cookie) else {
            return Err(failed("options.node and options.cookie are not set"));
        };
        if let Some(m) = unresolved([cookie.as_str()]) {
            return Err(CollectError::Failed(m));
        }
        let peer: NodeName = node.parse().map_err(failed)?;
        let port = match o.dist_port {
            Some(p) => p,
            None => {
                let hint = "check that the node is distributed (it has a -name or -sname), or set options.dist_port";
                let io = dial(peer.host(), o.epmd_port, "epmd", hint).await?;
                let entry = EpmdClient::new(io).get_node(peer.name()).await.map_err(failed)?;
                let missing =
                    || CollectError::Unavailable(format!("epmd on {} knows no node {:?}", peer.host(), peer.name()));
                entry.ok_or_else(missing)?.port
            }
        };
        let io = dial(peer.host(), port, "the node", "check options.node and its distribution port").await?;
        // the peer's host part fits whatever naming mode it runs in; without the PUBLISHED flag KRM is a hidden node
        let me = NodeName::new(name, peer.host()).map_err(failed)?;
        let creation = Creation::random();
        let mut shake = ClientSideHandshake::new(io, LocalNode::new(me.clone(), creation), cookie);
        let refused = |e: HandshakeError| match e {
            HandshakeError::CookieMismatch | HandshakeError::NotAllowed => CollectError::PermissionDenied(
                "the BEAM node refused the cookie: set options.cookie to the node's `erlang:get_cookie()`".into(),
            ),
            // a node with another cookie just hangs up
            HandshakeError::Io(e) if e.kind() == io::ErrorKind::UnexpectedEof => CollectError::PermissionDenied(
                "the BEAM node closed the connection: check options.cookie against its `erlang:get_cookie()`".into(),
            ),
            e => failed(e),
        };
        shake.execute_send_name(erl_dist::LOWEST_DISTRIBUTION_PROTOCOL_VERSION).await.map_err(refused)?;
        let (io, node) = shake.execute_rest(true).await.map_err(refused)?;
        let (tx, rx) = channel(io, node.flags);
        Ok(Self { tx, rx, me: Pid::new(me.to_string(), 1, 0, creation.get()), next: 0 })
    }

    /// Asks `rex` for every call and returns the answers in order; `None` where the call failed on the node.
    async fn ask(&mut self, calls: Vec<Call>) -> Result<Vec<Option<Term>>, CollectError> {
        let mut out = vec![None; calls.len()];
        let mut calls = calls.into_iter().enumerate();
        loop {
            let first = self.next;
            let mut at = Vec::new();
            for (i, call) in calls.by_ref().take(PIPELINE) {
                at.push(i);
                self.send(call).await?;
            }
            if at.is_empty() {
                return Ok(out);
            }
            let mut left = at.len();
            while left > 0 {
                let msg = match self.rx.recv().await.map_err(failed)? {
                    Message::Tick => {
                        self.tx.send(Message::Tick).await.map_err(failed)?;
                        continue;
                    }
                    Message::Send(m) => m.message,
                    Message::SendSender(m) => m.message,
                    _ => continue,
                };
                let Term::Tuple(Tuple { elements }) = msg else { continue };
                let Ok([Term::Reference(r), answer]) = <[Term; 2]>::try_from(elements) else { continue };
                // an answer to an earlier, timed out read has an older number
                let n = r.id.first().and_then(|id| id.checked_sub(first)).map(|n| n as usize);
                if let Some(i) = n.and_then(|n| at.get(n)) {
                    left -= 1;
                    let bad = matches!(&answer, Term::Tuple(t) if is_atom(t.elements.first(), "badrpc"));
                    out[*i] = (!bad).then_some(answer);
                }
            }
        }
    }

    async fn send(&mut self, call: Call) -> Result<(), CollectError> {
        // `scheduler_wall_time` stays on as long as the process that set it lives: `block_call` runs in `rex` itself,
        // `call` in a process of its own
        let kind = if matches!(call, Call::WallTimeOn) { "block_call" } else { "call" };
        let (m, f, args) = call.mfa();
        let id = Reference { node: self.me.node.clone(), id: vec![self.next, 0, 0], creation: self.me.creation };
        self.next = self.next.wrapping_add(1);
        let request = Tuple::from(vec![
            Atom::from(kind).into(),
            Atom::from(m).into(),
            Atom::from(f).into(),
            List::from(args).into(),
            self.me.clone().into(),
        ]);
        let msg = Tuple::from(vec![
            Atom::from("$gen_call").into(),
            Tuple::from(vec![self.me.clone().into(), id.into()]).into(),
            request.into(),
        ]);
        self.tx.send(Message::reg_send(self.me.clone(), Atom::from("rex"), msg.into())).await.map_err(failed)
    }
}

fn is_atom(t: Option<&Term>, name: &str) -> bool {
    matches!(t, Some(Term::Atom(a)) if a.name == name)
}

fn num(t: &Term) -> Option<f64> {
    match t {
        Term::FixInteger(FixInteger { value }) => Some(f64::from(*value)),
        Term::BigInteger(b) => b.value.to_string().parse().ok(),
        Term::Float(f) => Some(f.value),
        _ => None,
    }
}

fn items(t: &Term) -> Vec<Term> {
    match t {
        Term::List(l) => l.elements.clone(),
        // small integers travel as a string
        Term::ByteList(b) => b.bytes.iter().map(|b| FixInteger::from(*b).into()).collect(),
        Term::Tuple(t) => t.elements.clone(),
        _ => Vec::new(),
    }
}

/// One node, connected between reads.
#[derive(Default)]
pub struct Node {
    /// KRM's own node name, kept over reconnects: each new one is an atom the peer never frees.
    name: Option<String>,
    conn: Option<Conn>,
    /// `(active, total)` per scheduler at the previous read.
    wall: BTreeMap<u32, (f64, f64)>,
    wall_on: bool,
    /// The largest tables of the last scan: id and name.
    tables: Vec<(Term, String)>,
    scanned: Option<Instant>,
}

impl Node {
    pub async fn read(&mut self, o: &RuntimeOptions) -> Result<Reading, CollectError> {
        // the node drops a connection that was quiet for its tick time: connect again once
        let reused = self.conn.is_some();
        // the connection is only put back after a whole read, so a timeout cannot leave half an answer in it
        match self.attempt(o).await {
            Err(CollectError::Failed(_)) if reused => self.attempt(o).await,
            r => r,
        }
    }

    async fn attempt(&mut self, o: &RuntimeOptions) -> Result<Reading, CollectError> {
        let mut c = match self.conn.take() {
            Some(c) => c,
            None => {
                self.wall_on = false;
                let name = self.name.get_or_insert_with(|| format!("krm-{:08x}", crate::proto::random_u64() as u32));
                Conn::open(o, name).await?
            }
        };
        let mut calls = vec![Call::Memory];
        calls.extend(STATISTICS.iter().map(|k| Call::Statistics(k)));
        calls.extend(SYSTEM_INFO.iter().map(|k| Call::SystemInfo(k)));
        if o.allow_scheduler_wall_time {
            if !self.wall_on {
                c.ask(vec![Call::WallTimeOn]).await?;
                self.wall_on = true;
            }
            calls.push(Call::Statistics("scheduler_wall_time"));
        }
        let answers = c.ask(calls).await?;
        let mut r = Reading::default();
        self.statistics(&answers, &mut r);
        if o.ets_top > 0 {
            self.ets(&mut c, o.ets_top as usize, &mut r).await?;
        }
        self.conn = Some(c);
        r.non_empty("the node's rpc server did not answer")
    }

    fn statistics(&mut self, answers: &[Option<Term>], r: &mut Reading) {
        let stat = 1 + STATISTICS.len();
        for kv in answers[0].iter().flat_map(items) {
            if let [Term::Atom(k), v] = items(&kv).as_slice()
                && let Some(v) = num(v)
            {
                match k.name.as_str() {
                    "total" => {
                        r.push("beam.memory.total", &[], v);
                        r.push("krm.runtime.memory.heap", &[], v);
                    }
                    // `system` holds the others, and the `_used` ones are part of theirs
                    t @ ("processes" | "atom" | "binary" | "code" | "ets") => r.push("beam.memory", &[("type", t)], v),
                    _ => {}
                }
            }
        }
        let info = |k: &str| {
            let i = SYSTEM_INFO.iter().position(|s| *s == k)?;
            num(answers[stat + i].as_ref()?)
        };
        let list = |i: usize| answers[1 + i].as_ref().map(items).unwrap_or_default();
        for (i, q) in list(0).iter().enumerate() {
            r.opt("beam.run_queue.length", &[("scheduler", &(i + 1).to_string())], num(q));
        }
        r.opt("beam.reductions", &[], list(1).first().and_then(num));
        r.opt("beam.gc.count", &[], list(2).first().and_then(num));
        r.opt("beam.gc.reclaimed", &[], list(2).get(1).and_then(num).map(|w| w * WORD));
        for io in list(3) {
            if let [Term::Atom(k), v] = items(&io).as_slice() {
                r.opt("beam.io", &[("direction", &k.name)], num(v));
            }
        }
        for (metric, k) in [
            ("beam.scheduler.count", "schedulers_online"),
            ("beam.process.count", "process_count"),
            ("beam.process.limit", "process_limit"),
            ("beam.port.count", "port_count"),
            ("beam.port.limit", "port_limit"),
            ("beam.atom.count", "atom_count"),
            ("beam.atom.limit", "atom_limit"),
            ("beam.ets.count", "ets_count"),
            ("beam.ets.limit", "ets_limit"),
        ] {
            r.opt(metric, &[], info(k));
        }
        let online = info("schedulers_online").unwrap_or(f64::MAX);
        let mut now = BTreeMap::new();
        for s in answers.get(stat + SYSTEM_INFO.len()).into_iter().flatten().flat_map(items) {
            if let [Some(id), Some(active), Some(total)] = items(&s).iter().map(num).collect::<Vec<_>>()[..]
                && id <= online
            {
                now.insert(id as u32, (active, total));
            }
        }
        for (id, (active, total)) in &now {
            if let Some((a, t)) = self.wall.get(id)
                && total > t
            {
                let share = ((active - a) / (total - t)).clamp(0.0, 1.0);
                r.push("beam.scheduler.utilization", &[("scheduler", &id.to_string())], share);
            }
        }
        self.wall = now;
    }

    /// The `top` tables by memory.
    async fn ets(&mut self, c: &mut Conn, top: usize, r: &mut Reading) -> Result<(), CollectError> {
        if self.scanned.is_none_or(|t| t.elapsed() >= ETS_SCAN) {
            let all = c.ask(vec![Call::EtsAll]).await?.remove(0);
            let mut all = all.as_ref().map(items).unwrap_or_default();
            all.truncate(ETS_MAX);
            let sizes = c.ask(all.iter().map(|t| Call::EtsInfo(t.clone(), "memory")).collect()).await?;
            let mut sized: Vec<(f64, Term)> =
                sizes.iter().zip(all).filter_map(|(s, t)| Some((num(s.as_ref()?)?, t))).collect();
            sized.sort_by(|a, b| b.0.total_cmp(&a.0));
            sized.truncate(top);
            let names = c.ask(sized.iter().map(|(_, t)| Call::EtsInfo(t.clone(), "name")).collect()).await?;
            self.tables = sized
                .into_iter()
                .zip(names)
                .filter_map(|((_, t), n)| match n {
                    Some(Term::Atom(a)) => Some((t, a.name)),
                    _ => None,
                })
                .collect();
            self.scanned = Some(Instant::now());
        }
        let sizes = c.ask(self.tables.iter().map(|(t, _)| Call::EtsInfo(t.clone(), "memory")).collect()).await?;
        // unnamed tables may share a name
        let mut by_name: BTreeMap<&str, f64> = BTreeMap::new();
        for ((_, name), size) in self.tables.iter().zip(&sizes) {
            if let Some(v) = size.as_ref().and_then(num) {
                *by_name.entry(name).or_default() += v * WORD;
            }
        }
        for (name, v) in by_name {
            r.push("beam.ets.table.memory", &[("table", name)], v);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncReadExt;

    #[tokio::test]
    async fn a_new_connection_keeps_the_name() {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let o = RuntimeOptions {
            node: Some("app@127.0.0.1".into()),
            cookie: Some("c".into()),
            dist_port: Some(l.local_addr().unwrap().port()),
            ..Default::default()
        };
        // a node that hangs up after the first message, which holds the name of the caller
        let names = tokio::spawn(async move {
            let mut names = Vec::new();
            for _ in 0..2 {
                let (mut s, _) = l.accept().await.unwrap();
                let mut hello = vec![0; usize::from(s.read_u16().await.unwrap())];
                s.read_exact(&mut hello).await.unwrap();
                let hello = String::from_utf8_lossy(&hello).into_owned();
                names.push(hello[hello.find("krm-").unwrap()..].to_string());
            }
            names
        });
        let mut node = Node::default();
        for _ in 0..2 {
            assert!(node.read(&o).await.is_err());
        }
        let names = names.await.unwrap();
        assert!(names[0].ends_with("@127.0.0.1"), "{names:?}");
        assert_eq!(names[0], names[1]);
    }
}
