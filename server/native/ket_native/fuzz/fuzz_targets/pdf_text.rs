//! Fuzz the `pdf_text` parser (04 §25.2): any bytes must answer Ok or BadPdf, never panic.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let _ = ket_native::pdf::pdf_text(data, 5, 64 * 1024);
});
