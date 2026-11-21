//! Frame header (02 §4.3) for codec `none`, in the same check order as `Ket.Wire.decode/1`.
//! The edge parses headers and decompresses in Elixir; this path serves the `decode_frame`
//! fuzz target and tests.

use crate::reader::Reader;
use crate::{Batch, Error, OUTPUT_PER_BODY_BYTE, crc32c, decode_with};

const FLAG_DICT: u8 = 0x01;
const FLAG_CRC: u8 = 0x02;
const FLAG_RETRY: u8 = 0x04;
const FLAG_RESERVED: u8 = 0xF8;
const MAX_EVENTS: u16 = 1000;
const MAX_BODY: u32 = 4 * 1024 * 1024;

pub struct Frame<'a> {
    pub batch_id: [u8; 16],
    pub sent_at_ms: u64,
    pub retry: bool,
    pub batch: Batch<'a>,
}

pub fn decode_frame(frame: &[u8]) -> Result<Frame<'_>, Error> {
    let mut r = Reader::new(frame);
    if r.bytes(3)? != b"KPK" {
        return Err(Error::InvalidFrame);
    }
    if r.u8()? != 1 {
        return Err(Error::UnsupportedWireVersion);
    }
    let codec = r.u8()?;
    let flags = r.u8()?;
    let count = r.u16le()?;
    let batch_id = r.array()?;
    let sent_at_ms = r.u64le()?;
    let body_len = r.u32le()?;
    if flags & FLAG_RESERVED != 0 {
        return Err(Error::InvalidFrame);
    }
    if flags & FLAG_DICT != 0 {
        return Err(Error::UnsupportedDict);
    }
    let crc = if flags & FLAG_CRC != 0 {
        Some(r.u32le()?)
    } else {
        None
    };
    match count {
        0 => return Err(Error::InvalidFrame),
        n if n > MAX_EVENTS => return Err(Error::BatchTooLarge),
        _ if body_len > MAX_BODY => return Err(Error::BodyTooLarge),
        _ => {}
    }
    if codec != 0 {
        return Err(Error::UnsupportedCodec);
    }
    let body = r.bytes(body_len as usize)?;
    if !r.is_empty() || crc.is_some_and(|c| c != crc32c(body)) {
        return Err(Error::InvalidFrame);
    }
    let batch = decode_with(
        body,
        batch_id,
        Some(usize::from(count)),
        OUTPUT_PER_BODY_BYTE,
    )?;
    Ok(Frame {
        batch_id,
        sent_at_ms,
        retry: flags & FLAG_RETRY != 0,
        batch,
    })
}
