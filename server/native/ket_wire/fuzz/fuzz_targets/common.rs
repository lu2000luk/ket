//! Shared oracle: every map the decoder writes is a JSON object, and the total stays within the
//! output budget (02 §4.14).

fn assert_json_object(bytes: &[u8]) {
    let value: serde_json::Value =
        serde_json::from_slice(bytes).expect("decoder wrote invalid JSON");
    assert!(value.is_object());
}

/// Decodes every context and event of `batch`, checking the oracle; `input_len` bounds the output.
pub fn check(mut batch: ket_wire::Batch<'_>, input_len: usize) {
    let mut written = batch.sdk_stats.as_ref().map_or(0, |s| {
        assert_json_object(s);
        s.len()
    });
    let mut buf = Vec::new();
    for i in 0..batch.context_count() {
        buf.clear();
        // Errs only once the output budget is spent.
        let Ok(()) = batch.context_json(i, &mut buf) else {
            return;
        };
        assert_json_object(&buf);
        written += buf.len();
    }
    for &(app_user, _) in &batch.identity {
        assert!(batch.string(app_user).is_ok());
    }
    let mut ev = ket_wire::Event::default();
    while let Ok(true) = batch.next_event(&mut ev) {
        written += ev.properties.len() + ev.set.len() + ev.set_once.len();
        assert_json_object(&ev.properties);
        for map in [&ev.set, &ev.set_once] {
            if !map.is_empty() {
                assert_json_object(map);
            }
        }
    }
    assert!(written <= input_len * ket_wire::OUTPUT_PER_BODY_BYTE);
}
