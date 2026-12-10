//! A KRM native batch (docs/plan/26 §8.2): any input decodes or errors, never panics, and a decoded batch stays
//! within the point and def caps.
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|body: &[u8]| {
    if let Ok(b) = ket_wire::krm::decode(body) {
        assert!(b.points.len() <= ket_wire::krm::MAX_POINTS);
        assert!(b.defs.len() <= ket_wire::krm::MAX_DEFS);
    }
});
