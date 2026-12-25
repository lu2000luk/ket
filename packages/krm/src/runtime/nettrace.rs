//! The nettrace stream of an EventPipe session, as far as reading `EventCounters` needs it (26 §6.2).
//!
//! Checked on recordings of .NET 8 and .NET 10 (`tests/fixtures/runtimes/dotnet`), which both answer format 1 with
//! version 4 streams: `Nettrace`, the length-prefixed string `!FastSerialization.1`, then objects
//! (`05 05 01`, version, minimum reader version, type name, `06`, body, `06`) until a null tag. The body of a block is
//! its size, padding to 4 bytes counted from the start of the stream, a header with its own size and flags, then
//! events with compressed headers. Every size is checked, so a broken stream ends the session and nothing else.

use std::collections::HashMap;

/// Blocks are 100 KiB by default; the session asks for a 16 MiB buffer.
const MAX_BLOCK: usize = 64 << 20;

/// One value of a counter payload.
#[derive(Debug, Clone, PartialEq)]
pub enum Field {
    Num(f64),
    Text(String),
}

/// The payload of one `EventCounters` event, by field name.
pub type Counter = HashMap<String, Field>;

#[derive(Debug, Clone)]
struct Meta {
    provider: String,
    event: String,
    fields: Vec<(String, Kind)>,
}

#[derive(Debug, Clone)]
enum Kind {
    Object(Vec<(String, Kind)>),
    Scalar(i32),
}

/// Reads the stream as it arrives.
#[derive(Default)]
pub struct Parser {
    buf: Vec<u8>,
    /// Stream offset of `buf[0]`, for the padding of blocks.
    offset: usize,
    started: bool,
    pub done: bool,
    meta: HashMap<u32, Meta>,
}

/// A cursor whose reads fail at the end instead of panicking.
struct Cur<'a>(&'a [u8]);

impl<'a> Cur<'a> {
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let (a, b) = self.0.split_at_checked(n)?;
        self.0 = b;
        Some(a)
    }
    fn u8(&mut self) -> Option<u8> {
        self.take(1).map(|b| b[0])
    }
    fn u16(&mut self) -> Option<u16> {
        self.take(2).map(|b| u16::from_le_bytes(b.try_into().expect("2 bytes")))
    }
    fn i32(&mut self) -> Option<i32> {
        self.take(4).map(|b| i32::from_le_bytes(b.try_into().expect("4 bytes")))
    }
    fn len(&mut self) -> Option<usize> {
        self.i32().and_then(|v| usize::try_from(v).ok())
    }
    fn varint(&mut self) -> Option<u64> {
        let mut v = 0u64;
        for shift in (0..64).step_by(7) {
            let b = self.u8()?;
            v |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                return Some(v);
            }
        }
        None
    }
    /// NUL-terminated UTF-16.
    fn text(&mut self) -> Option<String> {
        let mut units = Vec::new();
        loop {
            match self.u16()? {
                0 => return Some(String::from_utf16_lossy(&units)),
                u => units.push(u),
            }
        }
    }
}

enum Step {
    /// Bytes used.
    Took(usize),
    More,
}

impl Parser {
    /// Adds received bytes and returns the counters they completed.
    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<Counter>, String> {
        self.buf.extend_from_slice(bytes);
        let mut out = Vec::new();
        let mut at = 0;
        while !self.done {
            match self.step(at, &mut out)? {
                Step::Took(n) => at += n,
                Step::More => break,
            }
        }
        self.buf.drain(..at);
        self.offset += at;
        Ok(out)
    }

    fn step(&mut self, at: usize, out: &mut Vec<Counter>) -> Result<Step, String> {
        const MAGIC: &[u8] = b"Nettrace\x14\0\0\0!FastSerialization.1";
        let all = &self.buf[at..];
        if !self.started {
            let n = all.len().min(MAGIC.len());
            if all[..n] != MAGIC[..n] {
                return Err("not a nettrace stream".into());
            }
            if n < MAGIC.len() {
                return Ok(Step::More);
            }
            self.started = true;
            return Ok(Step::Took(n));
        }
        // the null tag ends the stream
        if all.first() == Some(&1) {
            self.done = true;
            return Ok(Step::Took(1));
        }
        let mut c = Cur(all);
        let head = || -> Option<(i32, Vec<u8>)> {
            let c = &mut c;
            let tags = c.take(3)?;
            let version = c.i32()?;
            c.i32()?;
            let len = c.len().filter(|n| *n <= 64 && tags == [5, 5, 1])?;
            let name = c.take(len)?.to_vec();
            (c.u8()? == 6).then_some((version, name))
        }();
        let Some((version, name)) = head else {
            // a whole object header is never longer than this
            return if all.len() < 80 { Ok(Step::More) } else { Err("bad nettrace object".into()) };
        };
        let body = all.len() - c.0.len();
        let end = if name == b"Trace" {
            if version != 4 {
                return Err(format!("nettrace version {version} is not supported (only 4)"));
            }
            body + 48
        } else {
            let Some(size) = c.i32() else { return Ok(Step::More) };
            let size = usize::try_from(size).ok().filter(|s| *s <= MAX_BLOCK).ok_or("bad nettrace block size")?;
            let from = body + 4;
            let pad = (4 - (self.offset + at + from) % 4) % 4;
            let (from, to) = (from + pad, from + pad + size);
            if all.len() > to {
                let block = all[from..to].to_vec();
                match name.as_slice() {
                    b"MetadataBlock" => self.block(&block, true, out)?,
                    b"EventBlock" => self.block(&block, false, out)?,
                    // stacks and sequence points
                    _ => {}
                }
            }
            to
        };
        match self.buf[at..].get(end) {
            None => Ok(Step::More),
            Some(6) => Ok(Step::Took(end + 1)),
            Some(_) => Err("a nettrace object does not end where it should".into()),
        }
    }

    fn block(&mut self, b: &[u8], metadata: bool, out: &mut Vec<Counter>) -> Result<(), String> {
        let mut c = Cur(b);
        let (header, flags) = c.u16().zip(c.u16()).ok_or("short nettrace block")?;
        if flags & 1 == 0 {
            return Err("nettrace blocks without compressed headers are not supported".into());
        }
        c.take(usize::from(header).saturating_sub(4)).ok_or("short nettrace block header")?;
        let (mut id, mut size) = (0u32, 0usize);
        while !c.0.is_empty() {
            let mut event = || {
                let f = c.u8()?;
                if f & 1 != 0 {
                    id = c.varint()? as u32;
                }
                if f & 2 != 0 {
                    // sequence number, capture thread, processor
                    c.varint()?;
                    c.varint()?;
                    c.varint()?;
                }
                if f & 4 != 0 {
                    c.varint()?;
                }
                if f & 8 != 0 {
                    c.varint()?;
                }
                c.varint()?; // timestamp delta
                if f & 16 != 0 {
                    c.take(16)?;
                }
                if f & 32 != 0 {
                    c.take(16)?;
                }
                if f & 128 != 0 {
                    size = usize::try_from(c.varint()?).ok()?;
                }
                c.take(size)
            };
            let payload = event().ok_or("a nettrace event is cut off")?;
            if metadata {
                if let Some((id, m)) = parse_meta(payload) {
                    self.meta.insert(id, m);
                }
            } else if let Some(m) = self.meta.get(&id)
                && m.event == "EventCounters"
                && m.provider == "System.Runtime"
            {
                let mut counter = Counter::new();
                if read_fields(&mut Cur(payload), &m.fields, &mut counter).is_some() {
                    out.push(counter);
                }
            }
        }
        Ok(())
    }
}

fn parse_meta(b: &[u8]) -> Option<(u32, Meta)> {
    let mut c = Cur(b);
    let id = c.i32()? as u32;
    let provider = c.text()?;
    c.i32()?; // event id
    let event = c.text()?;
    c.take(8 + 4 + 4)?; // keywords, version, level
    let fields = parse_fields(&mut c, 0)?;
    Some((id, Meta { provider, event, fields }))
}

fn parse_fields(c: &mut Cur, depth: u8) -> Option<Vec<(String, Kind)>> {
    let count = c.len()?;
    if depth > 8 || count > 256 {
        return None;
    }
    (0..count)
        .map(|_| {
            let kind = match c.i32()? {
                1 => Kind::Object(parse_fields(c, depth + 1)?),
                t => Kind::Scalar(t),
            };
            Some((c.text()?, kind))
        })
        .collect()
}

/// `System.TypeCode` numbers.
fn read_fields(c: &mut Cur, fields: &[(String, Kind)], out: &mut Counter) -> Option<()> {
    for (name, kind) in fields {
        let v = match kind {
            Kind::Object(inner) => {
                read_fields(c, inner, out)?;
                continue;
            }
            Kind::Scalar(18) => Field::Text(c.text()?),
            Kind::Scalar(14) => Field::Num(f64::from_le_bytes(c.take(8)?.try_into().ok()?)),
            Kind::Scalar(13) => Field::Num(f64::from(f32::from_le_bytes(c.take(4)?.try_into().ok()?))),
            Kind::Scalar(9) => Field::Num(f64::from(c.i32()?)),
            // counters have no other types
            Kind::Scalar(_) => return None,
        };
        out.insert(name.clone(), v);
    }
    Some(())
}
