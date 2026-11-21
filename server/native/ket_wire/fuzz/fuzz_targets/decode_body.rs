//! Any body either fails with an `Error` or decodes to valid JSON maps within the output budget;
//! it never panics.
#![no_main]

use libfuzzer_sys::fuzz_target;

mod common;

fuzz_target!(|body: &[u8]| {
    if let Ok(batch) = ket_wire::decode(body, [0x5a; 16]) {
        common::check(batch, body.len());
    }
});
