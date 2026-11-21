//! Any body either fails with an `Error` or decodes to valid JSON maps; it never panics.
#![no_main]

use libfuzzer_sys::fuzz_target;

fn assert_json_object(bytes: &[u8]) {
    let value: serde_json::Value =
        serde_json::from_slice(bytes).expect("decoder wrote invalid JSON");
    assert!(value.is_object());
}

fuzz_target!(|body: &[u8]| {
    let Ok(mut batch) = ket_wire::decode(body, [0x5a; 16]) else {
        return;
    };
    let mut buf = Vec::new();
    for i in 0..batch.context_count() {
        buf.clear();
        batch
            .context_json(i, &mut buf)
            .expect("context index in range");
        assert_json_object(&buf);
    }
    let mut ev = ket_wire::Event::default();
    while let Ok(true) = batch.next_event(&mut ev) {
        assert_json_object(&ev.properties);
        for map in [&ev.set, &ev.set_once] {
            if !map.is_empty() {
                assert_json_object(map);
            }
        }
    }
});
