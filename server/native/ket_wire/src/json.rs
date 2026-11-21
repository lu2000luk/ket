//! JSON projection of KPK values (02 §4.5), written straight into a reusable output buffer.

use crate::reader::Reader;
use crate::{Error, Tables, Warnings};

/// Nested arrays/objects below a top-level map (02 §2.2: depth ≤ 8).
pub const MAX_DEPTH: u8 = 8;
/// 02 §2.2 edge limits, applied as on the JSON path (`Ket.Ingest.JSON`): longer string values are
/// truncated at a UTF-8 boundary, longer keys dropped with their value, both counted as warnings.
pub const MAX_STR: usize = 65_536;
pub const MAX_KEY: usize = 200;

pub const NULL: u8 = 0x00;
pub const FALSE: u8 = 0x01;
pub const TRUE: u8 = 0x02;
pub const INT: u8 = 0x03;
pub const FLOAT: u8 = 0x04;
pub const STR_REF: u8 = 0x05;
pub const INLINE_STR: u8 = 0x06;
pub const ARRAY: u8 = 0x07;
pub const OBJECT: u8 = 0x08;
pub const TIMESTAMP: u8 = 0x09;
pub const UUID_REF: u8 = 0x0A;
/// Typed schema fields only (§4.5): a 0/1 byte, and a tagged `Value`.
pub const BOOL: u8 = 0x10;
pub const ANY: u8 = 0xFF;

pub fn is_field_type(ty: u8) -> bool {
    matches!(ty, INT..=UUID_REF | BOOL | ANY)
}

pub struct Json<'t, 'a> {
    pub tables: &'t Tables<'a>,
    pub base_ts: u64,
    pub warnings: &'t mut Warnings,
    /// Max length of `out` (02 §4.14): string refs and arrays could otherwise expand without bound.
    pub cap: usize,
}

impl<'a> Json<'_, 'a> {
    /// A tagged `Value`.
    pub fn value(&mut self, r: &mut Reader<'a>, out: &mut Vec<u8>, depth: u8) -> Result<(), Error> {
        match r.u8()? {
            tag @ NULL..=UUID_REF => self.typed(tag, r, out, depth),
            _ => Err(Error::UnsupportedValue),
        }
    }

    /// A payload of type `ty` (a value tag or a schema field type).
    pub fn typed(
        &mut self,
        ty: u8,
        r: &mut Reader<'a>,
        out: &mut Vec<u8>,
        depth: u8,
    ) -> Result<(), Error> {
        match ty {
            NULL => out.extend_from_slice(b"null"),
            FALSE => out.extend_from_slice(b"false"),
            TRUE => out.extend_from_slice(b"true"),
            BOOL => match r.u8()? {
                0 => out.extend_from_slice(b"false"),
                1 => out.extend_from_slice(b"true"),
                _ => return Err(Error::InvalidFrame),
            },
            INT => out.extend_from_slice(itoa::Buffer::new().format(r.svarint()?).as_bytes()),
            FLOAT => {
                let f = f64::from_le_bytes(r.array()?);
                if f.is_finite() {
                    out.extend_from_slice(ryu::Buffer::new().format_finite(f).as_bytes());
                } else {
                    self.warnings.non_finite_float += 1;
                    out.extend_from_slice(b"null");
                }
            }
            STR_REF => {
                let s = self.tables.string(r.index()?)?;
                if s.s.len() > MAX_STR {
                    self.truncated(out, s.s);
                } else {
                    s.write(out);
                }
            }
            INLINE_STR => {
                let n = r.index()?;
                let s = std::str::from_utf8(r.bytes(n)?).map_err(|_| Error::InvalidFrame)?;
                if s.len() > MAX_STR {
                    self.truncated(out, s);
                } else {
                    write_str(out, s);
                }
            }
            ARRAY => {
                let depth = nest(depth)?;
                out.push(b'[');
                for i in 0..r.count(1)? {
                    if i > 0 {
                        out.push(b',');
                    }
                    self.value(r, out, depth)?;
                }
                out.push(b']');
            }
            OBJECT => {
                let depth = nest(depth)?;
                out.push(b'{');
                let mut first = true;
                for _ in 0..r.count(2)? {
                    let key = self.tables.string(r.index()?)?;
                    let mark = out.len();
                    if !first {
                        out.push(b',');
                    }
                    key.write(out);
                    out.push(b':');
                    self.value(r, out, depth)?;
                    if key.s.len() > MAX_KEY {
                        self.warnings.key_too_long += 1;
                        out.truncate(mark);
                    } else {
                        first = false;
                    }
                }
                out.push(b'}');
            }
            TIMESTAMP => {
                let delta = r.svarint()?;
                let ms = i64::try_from(self.base_ts)
                    .ok()
                    .and_then(|b| b.checked_add(delta));
                match ms.and_then(rfc3339) {
                    Some(ts) => out.extend_from_slice(&ts),
                    None => {
                        self.warnings.timestamp_out_of_range += 1;
                        out.extend_from_slice(b"null");
                    }
                }
            }
            UUID_REF => write_uuid(out, &self.tables.uuid(r.index()?)?),
            ANY => self.value(r, out, depth)?,
            _ => return Err(Error::UnsupportedValue),
        }
        if out.len() > self.cap {
            return Err(Error::OutputBudget);
        }
        Ok(())
    }
}

impl Json<'_, '_> {
    fn truncated(&mut self, out: &mut Vec<u8>, s: &str) {
        self.warnings.string_truncated += 1;
        let mut n = MAX_STR;
        while !s.is_char_boundary(n) {
            n -= 1;
        }
        write_str(out, &s[..n]);
    }
}

fn nest(depth: u8) -> Result<u8, Error> {
    if depth < MAX_DEPTH {
        Ok(depth + 1)
    } else {
        Err(Error::InvalidFrame)
    }
}

/// True when `s` needs no JSON escaping.
pub fn is_plain(s: &str) -> bool {
    s.bytes().all(|b| b >= 0x20 && b != b'"' && b != b'\\')
}

pub fn write_str(out: &mut Vec<u8>, s: &str) {
    out.push(b'"');
    let mut rest = s.as_bytes();
    while let Some(i) = rest
        .iter()
        .position(|&b| b < 0x20 || b == b'"' || b == b'\\')
    {
        let (plain, tail) = rest.split_at(i);
        out.extend_from_slice(plain);
        let Some((&b, tail)) = tail.split_first() else {
            break;
        };
        match b {
            b'"' => out.extend_from_slice(b"\\\""),
            b'\\' => out.extend_from_slice(b"\\\\"),
            b'\n' => out.extend_from_slice(b"\\n"),
            b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            _ => out.extend_from_slice(&[b'\\', b'u', b'0', b'0', hex(b >> 4), hex(b)]),
        }
        rest = tail;
    }
    out.extend_from_slice(rest);
    out.push(b'"');
}

fn hex(nibble: u8) -> u8 {
    match nibble & 0xf {
        n @ 0..10 => b'0' + n,
        n => b'a' + n - 10,
    }
}

pub fn write_uuid(out: &mut Vec<u8>, u: &[u8; 16]) {
    out.push(b'"');
    for (i, &b) in u.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            out.push(b'-');
        }
        out.extend_from_slice(&[hex(b >> 4), hex(b)]);
    }
    out.push(b'"');
}

/// `"YYYY-MM-DDTHH:MM:SS.mmmZ"` (quoted) for years 0000–9999, else `None`.
pub fn rfc3339(ms: i64) -> Option<[u8; 26]> {
    let (days, ms_of_day) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000));
    // civil_from_days (H. Hinnant), proleptic Gregorian.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    if !(0..=9999).contains(&year) {
        return None;
    }
    let mut b = *b"\"0000-00-00T00:00:00.000Z\"";
    let mut put = |at: usize, width: usize, mut v: i64| {
        for i in (at..at + width).rev() {
            if let Some(d) = b.get_mut(i) {
                *d = b'0' + (v % 10) as u8;
            }
            v /= 10;
        }
    };
    put(1, 4, year);
    put(6, 2, month);
    put(9, 2, day);
    put(12, 2, ms_of_day / 3_600_000);
    put(15, 2, ms_of_day / 60_000 % 60);
    put(18, 2, ms_of_day / 1000 % 60);
    put(21, 3, ms_of_day % 1000);
    Some(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timestamps() {
        let s = |ms| rfc3339(ms).map(|b| String::from_utf8(b.to_vec()).unwrap());
        assert_eq!(s(0).unwrap(), "\"1970-01-01T00:00:00.000Z\"");
        assert_eq!(
            s(1_795_168_801_500).unwrap(),
            "\"2026-11-20T10:00:01.500Z\""
        );
        assert_eq!(s(951_782_400_000).unwrap(), "\"2000-02-29T00:00:00.000Z\"");
        assert_eq!(s(-1).unwrap(), "\"1969-12-31T23:59:59.999Z\"");
        assert_eq!(
            s(-62_167_219_200_000).unwrap(),
            "\"0000-01-01T00:00:00.000Z\""
        );
        assert_eq!(
            s(253_402_300_799_999).unwrap(),
            "\"9999-12-31T23:59:59.999Z\""
        );
        assert_eq!(s(253_402_300_800_000), None);
        assert_eq!(s(-62_167_219_200_001), None);
        assert_eq!(s(i64::MIN), None);
    }

    #[test]
    fn escaping() {
        let mut out = Vec::new();
        write_str(&mut out, "a\"b\\c\nd\u{1}é");
        assert_eq!(out, "\"a\\\"b\\\\c\\nd\\u0001é\"".as_bytes());
        assert!(is_plain("https://ket.dev/é") && !is_plain("a\"b"));
    }
}
