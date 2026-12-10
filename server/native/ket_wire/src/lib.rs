//! KPK v1 body decoder (docs/plan/02-ingestion-and-data-model.md §4).
//!
//! One forward pass: [`decode`] validates the tables, then [`Batch::next_event`] decodes each
//! event into a reusable [`Event`] whose maps are already JSON text (context merged under the
//! event properties). Framing and decompression happen in Elixir (`Ket.Wire`).
#![forbid(unsafe_code)]
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::indexing_slicing
    )
)]

mod crc;
mod frame;
mod json;
pub mod krm;
#[cfg(feature = "nif")]
mod nif;
mod reader;

pub use crc::crc32c;
pub use frame::{Frame, decode_frame};

use json::Json;
use reader::Reader;
use std::ops::Range;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// Malformed or truncated body (400 `invalid_frame`).
    InvalidFrame,
    /// Reserved critical section type (400 `unsupported_section`).
    UnsupportedSection,
    /// Reserved value tag or schema field type (400 `unsupported_value`).
    UnsupportedValue,
    /// Frame errors, from [`decode_frame`] only (the edge checks the header in Elixir).
    UnsupportedWireVersion,
    UnsupportedCodec,
    UnsupportedDict,
    BatchTooLarge,
    BodyTooLarge,
    /// The output budget is spent. A caller that decoded with the full [`OUTPUT_PER_BODY_BYTE`]
    /// reports it as `invalid_frame`; with the smaller non-dirty budget it retries on a dirty
    /// scheduler (`Ket.Wire`).
    OutputBudget,
}

/// Per-batch counts of values or events the decoder replaced or dropped.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Warnings {
    /// NaN/Inf floats written as `null`.
    pub non_finite_float: u32,
    /// Timestamp values outside years 0000–9999 written as `null`.
    pub timestamp_out_of_range: u32,
    /// Events with neither `anon` nor `app_user`, skipped.
    pub missing_distinct_id: u32,
    /// String values over 64 KiB, truncated (02 §2.2).
    pub string_truncated: u32,
    /// Keys over 200 B, dropped with their value (02 §2.2).
    pub key_too_long: u32,
    /// Top-level maps (properties, set, set_once) past 512 keys; the rest is dropped (02 §2.2).
    pub properties_truncated: u32,
}

const STRINGS: u8 = 0x01;
const UUIDS: u8 = 0x02;
const CONTEXTS: u8 = 0x03;
const SCHEMAS: u8 = 0x04;
const EVENTS: u8 = 0x05;
const SDK_STATS: u8 = 0x80;
const IDENTITY: u8 = 0x81;

const HAS_UUID: u8 = 1;
const HAS_EXTRA: u8 = 1 << 1;
const HAS_SET: u8 = 1 << 2;
const HAS_SET_ONCE: u8 = 1 << 3;
const HAS_UNSET: u8 = 1 << 4;
const HAS_GROUPS: u8 = 1 << 5;

const MAX_SCHEMA_FIELDS: usize = 64;
/// 02 §4.14: all JSON written is bounded by a multiple of `body_len` (64 × 4 MiB = 256 MiB =
/// 1000 events × 256 KiB). Not 4×: repeated string refs make ~20× normal (web-1000 fixture: 19×).
pub const OUTPUT_PER_BODY_BYTE: usize = 64;
/// The budget on a normal scheduler (02 §4.14); a batch past it is retried with the full one.
pub const NORMAL_OUTPUT_PER_BODY_BYTE: usize = 8;
/// SPEC §4: caps that keep table allocation a small multiple of `body_len`.
const MAX_EVENTS: usize = 1000;
const MAX_STRINGS: usize = 65_536;
const MAX_TOKEN: usize = 4096;
/// 02 §2.2 "single event encoded": properties + set + set_once of one event, and one context.
const MAX_EVENT_JSON: usize = 256 * 1024;
/// 02 §2.2: keys per top-level map (properties including context keys, set, set_once).
const MAX_KEYS: usize = 512;

/// A STRINGS entry, UTF-8 validated once.
struct Str<'a> {
    s: &'a str,
    /// Needs no JSON escaping (the common case: a plain copy).
    plain: bool,
}

impl Str<'_> {
    fn write(&self, out: &mut Vec<u8>) {
        if self.plain {
            out.push(b'"');
            out.extend_from_slice(self.s.as_bytes());
            out.push(b'"');
        } else {
            json::write_str(out, self.s);
        }
    }
}

struct Schema {
    name: usize,
    fields: Range<usize>,
}

#[derive(Default)]
pub struct Tables<'a> {
    strings: Vec<Str<'a>>,
    uuids: &'a [u8],
    /// Per context: its range in `ctx_entries`.
    contexts: Vec<Range<usize>>,
    /// `(key, JSON value range in ctx_json)`, keys unique per context.
    ctx_entries: Vec<(usize, Range<usize>)>,
    ctx_json: Vec<u8>,
    schemas: Vec<Schema>,
    /// `(key, type)` for every schema, sliced by `Schema::fields`.
    fields: Vec<(usize, u8)>,
}

impl<'a> Tables<'a> {
    fn string(&self, i: usize) -> Result<&Str<'a>, Error> {
        self.strings.get(i).ok_or(Error::InvalidFrame)
    }

    fn uuid(&self, i: usize) -> Result<[u8; 16], Error> {
        let start = i.checked_mul(16).ok_or(Error::InvalidFrame)?;
        let end = start.checked_add(16).ok_or(Error::InvalidFrame)?;
        let bytes = self.uuids.get(start..end).ok_or(Error::InvalidFrame)?;
        bytes.try_into().map_err(|_| Error::InvalidFrame)
    }

    fn uuid_count(&self) -> usize {
        self.uuids.len() / 16
    }

    fn context(&self, i: usize) -> Result<&[(usize, Range<usize>)], Error> {
        let range = self.contexts.get(i).ok_or(Error::InvalidFrame)?;
        self.ctx_entries
            .get(range.clone())
            .ok_or(Error::InvalidFrame)
    }
}

/// One decoded event. Buffers are reused across [`Batch::next_event`] calls.
#[derive(Default)]
pub struct Event {
    /// 0-based position in EVENTS (skipped events count too).
    pub index: usize,
    /// STRINGS index of the event name.
    pub name: usize,
    /// Client clock, uncorrected.
    pub ts_ms: u64,
    /// STRINGS indexes.
    pub anon: Option<usize>,
    pub app_user: Option<usize>,
    /// UUIDS index.
    pub session: Option<usize>,
    /// CONTEXTS index.
    pub context: Option<usize>,
    pub consent: u16,
    /// Explicit, or derived per §4.9.
    pub uuid: [u8; 16],
    /// JSON object: schema fields, then `extra`, then unshadowed context keys.
    pub properties: Vec<u8>,
    /// JSON object, or empty when absent.
    pub set: Vec<u8>,
    /// JSON object, or empty when absent.
    pub set_once: Vec<u8>,
    /// STRINGS indexes.
    pub unset: Vec<usize>,
    /// `(type, key)` STRINGS indexes.
    pub groups: Vec<(usize, usize)>,
}

pub struct Batch<'a> {
    pub base_ts: u64,
    /// The EVENTS count, including events skipped with a warning.
    pub event_count: usize,
    pub warnings: Warnings,
    /// `0x81 IDENTITY`: `(app_user STRINGS index, Ket user token)` in section order.
    pub identity: Vec<(usize, &'a [u8])>,
    /// `0x80 SDK_STATS` as a JSON object.
    pub sdk_stats: Option<Vec<u8>>,
    tables: Tables<'a>,
    batch_id: [u8; 16],
    events: Reader<'a>,
    next: usize,
    /// Per STRINGS entry, the stamp of the last top-level map that wrote it as a key.
    seen: Vec<u32>,
    stamp: u32,
    /// JSON bytes the batch may still write (`OUTPUT_PER_BODY_BYTE`).
    budget: usize,
}

/// Parses the section framing and the tables. Events are decoded lazily by [`Batch::next_event`].
pub fn decode(body: &[u8], batch_id: [u8; 16]) -> Result<Batch<'_>, Error> {
    decode_with(body, batch_id, None, OUTPUT_PER_BODY_BYTE)
}

/// [`decode`] with the frame header's `event_count` (checked against the EVENTS count as soon as
/// that section's header is read) and an output budget of `output_per_byte` × `body.len()`.
pub fn decode_with(
    body: &[u8],
    batch_id: [u8; 16],
    event_count: Option<usize>,
    output_per_byte: usize,
) -> Result<Batch<'_>, Error> {
    let max_count = event_count.unwrap_or(MAX_EVENTS);
    let mut r = Reader::new(body);
    let base_ts = r.u64le()?;
    let mut t = Tables::default();
    let mut warnings = Warnings::default();
    let mut seen = Vec::new();
    let mut stamp = 0;
    let mut events = None;
    let mut identity = Vec::new();
    let mut sdk_stats = None;
    let mut last = None;
    let mut required = 0u8;
    let mut budget = body.len().saturating_mul(output_per_byte);

    while !r.is_empty() {
        let ty = r.u8()?;
        let len = r.index()?;
        let mut p = Reader::new(r.bytes(len)?);
        if last.is_some_and(|l| ty <= l) {
            return Err(Error::InvalidFrame);
        }
        last = Some(ty);
        match ty {
            STRINGS => {
                let n = p.count(1)?;
                if n > MAX_STRINGS {
                    return Err(Error::InvalidFrame);
                }
                t.strings.reserve_exact(n);
                for _ in 0..n {
                    let len = p.index()?;
                    let s = std::str::from_utf8(p.bytes(len)?).map_err(|_| Error::InvalidFrame)?;
                    t.strings.push(Str {
                        s,
                        plain: json::is_plain(s),
                    });
                }
                seen = vec![0; n];
            }
            UUIDS => {
                let n = p.count(16)?;
                t.uuids = p.bytes(n * 16)?;
            }
            CONTEXTS => {
                let n = p.count(1)?;
                if n > max_count {
                    return Err(Error::InvalidFrame);
                }
                let mut json = Json {
                    tables: &t,
                    base_ts,
                    warnings: &mut warnings,
                    cap: 0,
                };
                let (mut ranges, mut entries, mut buf) =
                    (Vec::with_capacity(n), Vec::new(), Vec::new());
                for _ in 0..n {
                    stamp += 1;
                    json.cap = budget.min(buf.len() + MAX_EVENT_JSON);
                    let start = entries.len();
                    for _ in 0..p.count(2)? {
                        let key = p.index()?;
                        json.tables.string(key)?;
                        let at = buf.len();
                        json.value(&mut p, &mut buf, 0)?;
                        let slot = seen.get_mut(key).ok_or(Error::InvalidFrame)?;
                        if *slot == stamp {
                            buf.truncate(at);
                        } else {
                            *slot = stamp;
                            entries.push((key, at..buf.len()));
                        }
                    }
                    ranges.push(start..entries.len());
                }
                budget = budget.saturating_sub(buf.len());
                (t.contexts, t.ctx_entries, t.ctx_json) = (ranges, entries, buf);
            }
            SCHEMAS => {
                for _ in 0..p.count(2)? {
                    let name = p.index()?;
                    t.string(name)?;
                    let nf = p.index()?;
                    if nf > MAX_SCHEMA_FIELDS {
                        return Err(Error::InvalidFrame);
                    }
                    let start = t.fields.len();
                    for _ in 0..nf {
                        let key = p.index()?;
                        t.string(key)?;
                        let ty = p.u8()?;
                        if !json::is_field_type(ty) {
                            return Err(Error::UnsupportedValue);
                        }
                        t.fields.push((key, ty));
                    }
                    t.schemas.push(Schema {
                        name,
                        fields: start..t.fields.len(),
                    });
                }
            }
            EVENTS => {
                let n = p.count(1)?;
                if event_count.is_some_and(|c| c != n) {
                    return Err(Error::InvalidFrame);
                }
                events = Some((n, p));
                p = Reader::default();
            }
            SDK_STATS => {
                let mut buf = Vec::new();
                Json {
                    tables: &t,
                    base_ts,
                    warnings: &mut warnings,
                    cap: budget.min(MAX_EVENT_JSON),
                }
                .typed(json::OBJECT, &mut p, &mut buf, 0)?;
                budget = budget.saturating_sub(buf.len());
                sdk_stats = Some(buf);
            }
            IDENTITY => {
                let n = p.count(2)?;
                // EVENTS sorts before IDENTITY, so its count is known; at most one entry per event.
                if events.as_ref().is_none_or(|&(ec, _)| n > ec) {
                    return Err(Error::InvalidFrame);
                }
                identity.reserve_exact(n);
                for _ in 0..n {
                    let app_user = p.index()?;
                    t.string(app_user)?;
                    let len = p.index()?;
                    let token = p.bytes(len)?;
                    if len > MAX_TOKEN || !token.is_ascii() {
                        return Err(Error::InvalidFrame);
                    }
                    identity.push((app_user, token));
                }
            }
            0x82..=0xFF => continue,
            _ => return Err(Error::UnsupportedSection),
        }
        if !p.is_empty() {
            return Err(Error::InvalidFrame);
        }
        required |= match ty {
            STRINGS => 1,
            SCHEMAS => 2,
            _ => 0,
        };
    }

    match events {
        Some((event_count, events)) if required == 3 && t.contexts.len() <= event_count => {
            Ok(Batch {
                base_ts,
                event_count,
                warnings,
                identity,
                sdk_stats,
                tables: t,
                batch_id,
                events,
                next: 0,
                seen,
                stamp,
                budget,
            })
        }
        _ => Err(Error::InvalidFrame),
    }
}

impl<'a> Batch<'a> {
    pub fn string(&self, i: usize) -> Result<&'a str, Error> {
        Ok(self.tables.string(i)?.s)
    }

    pub fn string_count(&self) -> usize {
        self.tables.strings.len()
    }

    pub fn uuid(&self, i: usize) -> Result<[u8; 16], Error> {
        self.tables.uuid(i)
    }

    pub fn uuid_count(&self) -> usize {
        self.tables.uuid_count()
    }

    pub fn context_count(&self) -> usize {
        self.tables.contexts.len()
    }

    /// Appends context `i` as a JSON object (counted against the batch's output budget).
    pub fn context_json(&mut self, i: usize, out: &mut Vec<u8>) -> Result<(), Error> {
        let start = out.len();
        out.push(b'{');
        for (n, (key, value)) in self.tables.context(i)?.iter().enumerate() {
            if n > 0 {
                out.push(b',');
            }
            self.tables.string(*key)?.write(out);
            out.push(b':');
            out.extend_from_slice(
                self.tables
                    .ctx_json
                    .get(value.clone())
                    .ok_or(Error::InvalidFrame)?,
            );
        }
        out.push(b'}');
        self.budget = self
            .budget
            .checked_sub(out.len() - start)
            .ok_or(Error::OutputBudget)?;
        Ok(())
    }

    /// Decodes the next accepted event into `ev`; `Ok(false)` once EVENTS is exhausted.
    pub fn next_event(&mut self, ev: &mut Event) -> Result<bool, Error> {
        while self.next < self.event_count {
            let index = self.next;
            self.next += 1;
            if self.read_event(index, ev)? {
                return Ok(true);
            }
            self.warnings.missing_distinct_id += 1;
        }
        if self.events.is_empty() {
            Ok(false)
        } else {
            Err(Error::InvalidFrame)
        }
    }

    /// Returns whether the event has a distinct id (02 §4.7); the record is consumed either way.
    fn read_event(&mut self, index: usize, ev: &mut Event) -> Result<bool, Error> {
        let t = &self.tables;
        let r = &mut self.events;
        let head = r.u8()?;
        if head & 0xC0 != 0 {
            return Err(Error::InvalidFrame);
        }
        let schema = t.schemas.get(r.index()?).ok_or(Error::InvalidFrame)?;
        let fields = t
            .fields
            .get(schema.fields.clone())
            .ok_or(Error::InvalidFrame)?;
        ev.index = index;
        ev.name = schema.name;
        ev.ts_ms = self
            .base_ts
            .checked_add(r.uvarint()?)
            .ok_or(Error::InvalidFrame)?;
        ev.anon = r.opt_ref(t.strings.len())?;
        ev.app_user = r.opt_ref(t.strings.len())?;
        ev.session = r.opt_ref(t.uuid_count())?;
        ev.context = r.opt_ref(t.contexts.len())?;
        ev.consent = r.u16le()?;
        ev.uuid = if head & HAS_UUID != 0 {
            t.uuid(r.index()?)?
        } else {
            derive_uuid(ev.ts_ms, &self.batch_id, index)
        };
        let presence = r.bytes(fields.len().div_ceil(8))?;
        let cap = self.budget.min(MAX_EVENT_JSON);
        let mut used = 0;
        let mut json = Json {
            tables: t,
            base_ts: self.base_ts,
            warnings: &mut self.warnings,
            cap,
        };

        let out = &mut ev.properties;
        out.clear();
        out.push(b'{');
        self.stamp += 1;
        let mut map = TopMap::new(&mut self.seen, self.stamp);
        for (i, &(key, ty)) in fields.iter().enumerate() {
            if presence.get(i / 8).is_some_and(|b| b >> (i % 8) & 1 == 1) {
                let mark = out.len();
                let fresh = map.key(out, t, key, json.warnings)?;
                json.typed(ty, r, out, 0)?;
                if !fresh {
                    out.truncate(mark);
                }
            }
        }
        if head & HAS_EXTRA != 0 {
            map.members(&mut json, r, out)?;
        }
        if let Some(c) = ev.context {
            for (key, value) in t.context(c)? {
                if map.key(out, t, *key, json.warnings)? {
                    out.extend_from_slice(
                        t.ctx_json.get(value.clone()).ok_or(Error::InvalidFrame)?,
                    );
                }
            }
        }
        out.push(b'}');
        charge(&mut used, out.len(), cap)?;

        for (bit, out) in [(HAS_SET, &mut ev.set), (HAS_SET_ONCE, &mut ev.set_once)] {
            out.clear();
            if head & bit != 0 {
                json.cap = cap - used;
                out.push(b'{');
                self.stamp += 1;
                TopMap::new(&mut self.seen, self.stamp).members(&mut json, r, out)?;
                out.push(b'}');
                charge(&mut used, out.len(), cap)?;
            }
        }
        self.budget -= used;

        ev.unset.clear();
        if head & HAS_UNSET != 0 {
            for _ in 0..r.count(1)? {
                let key = r.index()?;
                t.string(key)?;
                ev.unset.push(key);
            }
        }
        ev.groups.clear();
        if head & HAS_GROUPS != 0 {
            for _ in 0..r.count(2)? {
                let (ty, key) = (r.index()?, r.index()?);
                t.string(ty)?;
                t.string(key)?;
                ev.groups.push((ty, key));
            }
        }
        Ok(ev.anon.is_some() || ev.app_user.is_some())
    }
}

/// Adds a finished map's length to `used`; past `cap` the batch is `invalid_frame`.
fn charge(used: &mut usize, len: usize, cap: usize) -> Result<(), Error> {
    *used += len;
    if *used > cap {
        Err(Error::OutputBudget)
    } else {
        Ok(())
    }
}

/// A top-level JSON object (properties, set, set_once) where the first write of a key wins.
struct TopMap<'s> {
    seen: &'s mut [u32],
    stamp: u32,
    first: bool,
    /// Keys written so far, against `MAX_KEYS`.
    keys: usize,
}

impl<'s> TopMap<'s> {
    fn new(seen: &'s mut [u32], stamp: u32) -> Self {
        TopMap {
            seen,
            stamp,
            first: true,
            keys: 0,
        }
    }

    /// Writes `"key":` and returns true, or writes nothing and returns false for a repeated key,
    /// a key over 200 B or one past the 512th (02 §2.2); the caller then drops the value.
    fn key(
        &mut self,
        out: &mut Vec<u8>,
        t: &Tables,
        key: usize,
        warnings: &mut Warnings,
    ) -> Result<bool, Error> {
        let slot = self.seen.get_mut(key).ok_or(Error::InvalidFrame)?;
        if *slot == self.stamp {
            return Ok(false);
        }
        if t.string(key)?.s.len() > json::MAX_KEY {
            warnings.key_too_long += 1;
            return Ok(false);
        }
        if self.keys >= MAX_KEYS {
            // one warning per map, as on the JSON path. The kept subset differs: here the first 512 in frame
            // order (schema fields, extras, then context), there the 512 smallest keys (Ket.Ingest.JSON.cap/1)
            if self.keys == MAX_KEYS {
                warnings.properties_truncated += 1;
                self.keys += 1;
            }
            return Ok(false);
        }
        self.keys += 1;
        *slot = self.stamp;
        if !self.first {
            out.push(b',');
        }
        self.first = false;
        t.string(key)?.write(out);
        out.push(b':');
        Ok(true)
    }

    /// The entries of a `Map`.
    fn members<'a>(
        &mut self,
        json: &mut Json<'_, 'a>,
        r: &mut Reader<'a>,
        out: &mut Vec<u8>,
    ) -> Result<(), Error> {
        for _ in 0..r.count(2)? {
            let key = r.index()?;
            let mark = out.len();
            let fresh = self.key(out, json.tables, key, json.warnings)?;
            json.value(r, out, 0)?;
            if !fresh {
                out.truncate(mark);
            }
        }
        Ok(())
    }
}

/// 02 §4.9: a UUIDv7 from the event time, the batch id and the event index.
fn derive_uuid(ts_ms: u64, batch_id: &[u8; 16], index: usize) -> [u8; 16] {
    let mut u = *batch_id;
    let [_, _, t @ ..] = ts_ms.to_be_bytes();
    u[..6].copy_from_slice(&t);
    u[6] = 0x70 | (batch_id[6] & 0x0f);
    u[8] = 0x80 | (batch_id[8] & 0x3f);
    let [_, i @ ..] = (index as u64).to_be_bytes();
    for (b, x) in u[9..].iter_mut().zip(i) {
        *b ^= x;
    }
    u
}

#[cfg(test)]
mod tests;
