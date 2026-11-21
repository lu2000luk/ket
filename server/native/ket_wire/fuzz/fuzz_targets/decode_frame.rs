//! A whole frame (header plus codec-none body, 02 §4.3): same oracle as `decode_body`. Seeded
//! from packages/wire/vectors.
#![no_main]

use libfuzzer_sys::fuzz_target;

mod common;

fuzz_target!(|frame: &[u8]| {
    if let Ok(f) = ket_wire::decode_frame(frame) {
        common::check(f.batch, frame.len());
    }
});
