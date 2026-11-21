use super::*;
use json::*;

fn hex(s: &str) -> Vec<u8> {
    let s: String = s.split_whitespace().collect();
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap())
        .collect()
}

fn uv(mut n: u64) -> Vec<u8> {
    let mut out = Vec::new();
    while n >= 0x80 {
        out.push(n as u8 | 0x80);
        n >>= 7;
    }
    out.push(n as u8);
    out
}

fn sv(n: i64) -> Vec<u8> {
    uv(((n << 1) ^ (n >> 63)) as u64)
}

fn section(ty: u8, payload: &[u8]) -> Vec<u8> {
    [&[ty][..], &uv(payload.len() as u64), payload].concat()
}

fn strings(list: &[&str]) -> Vec<u8> {
    let mut p = uv(list.len() as u64);
    for s in list {
        p.extend(uv(s.len() as u64));
        p.extend(s.as_bytes());
    }
    section(STRINGS, &p)
}

/// A body with base_ts = 1000.
fn body(sections: &[Vec<u8>]) -> Vec<u8> {
    [1000u64.to_le_bytes().to_vec(), sections.concat()].concat()
}

#[derive(Debug, PartialEq)]
struct Decoded {
    name: String,
    ts_ms: u64,
    anon: Option<String>,
    app_user: Option<String>,
    session: Option<usize>,
    context: Option<usize>,
    consent: u16,
    uuid: [u8; 16],
    properties: String,
    set: String,
    set_once: String,
    unset: Vec<String>,
    groups: Vec<(String, String)>,
}

fn decode_all(body: &[u8], batch_id: [u8; 16]) -> Result<(Vec<Decoded>, Warnings), Error> {
    let mut batch = decode(body, batch_id)?;
    let mut ev = Event::default();
    let mut out = Vec::new();
    while batch.next_event(&mut ev)? {
        let s = |i: usize| batch.string(i).unwrap().to_string();
        let text = |b: &[u8]| String::from_utf8(b.to_vec()).unwrap();
        out.push(Decoded {
            name: s(ev.name),
            ts_ms: ev.ts_ms,
            anon: ev.anon.map(s),
            app_user: ev.app_user.map(s),
            session: ev.session,
            context: ev.context,
            consent: ev.consent,
            uuid: ev.uuid,
            properties: text(&ev.properties),
            set: text(&ev.set),
            set_once: text(&ev.set_once),
            unset: ev.unset.iter().map(|&k| s(k)).collect(),
            groups: ev.groups.iter().map(|&(t, k)| (s(t), s(k))).collect(),
        });
    }
    Ok((out, batch.warnings))
}

const BATCH_ID: &str = "01 9a a0 f1 2c 3d 7a 11 9b 22 33 44 55 66 77 88";

/// 02 §4.11, byte for byte (lengths are the plan's, not recomputed).
fn worked_example() -> Vec<u8> {
    let lp = |s: &str| [&[s.len() as u8][..], s.as_bytes()].concat();
    [
        hex("00 0d 66 f8 a1 01 00 00 01 6b 0c"),
        ["$pageview", "$current_url", "https://ket.dev/pricing", "anon_7f3a", "signup_clicked"]
            .iter()
            .chain(&["plan", "pro", "seats", "$os", "macOS", "$lib", "web"])
            .flat_map(|s| lp(s))
            .collect(),
        hex("02 11 01 01 9a a0 f1 2c 3d 7e 4f 8a 5b 6c 7d 8e 9f a0 b1"),
        hex("03 08 01 02 08 05 09 0a 05 0b"),
        hex("04 09 02 00 01 01 05 04 01 05 05"),
        hex("05 1c 02 00 00 00 04 00 01 01 01 40 01 02 02 01 dc 0b 04 00 01 01 01 40 01 06 01 07 03 06"),
    ]
    .concat()
}

#[test]
fn worked_example_decodes() {
    let body = worked_example();
    assert_eq!(body.len(), 187);
    let id: [u8; 16] = hex(BATCH_ID).try_into().unwrap();
    let mut batch = decode(&body, id).unwrap();
    assert_eq!(batch.base_ts, 1_795_168_800_000);
    let mut ctx = Vec::new();
    batch.context_json(0, &mut ctx).unwrap();
    assert_eq!(ctx, br#"{"$os":"macOS","$lib":"web"}"#);

    let (events, warnings) = decode_all(&body, id).unwrap();
    assert_eq!(warnings, Warnings::default());
    let common = |name: &str, ts_ms, properties: &str, uuid: &str| Decoded {
        name: name.into(),
        ts_ms,
        anon: Some("anon_7f3a".into()),
        app_user: None,
        session: Some(0),
        context: Some(0),
        consent: 0x4001,
        uuid: hex(uuid).try_into().unwrap(),
        properties: properties.into(),
        set: String::new(),
        set_once: String::new(),
        unset: vec![],
        groups: vec![],
    };
    assert_eq!(
        events,
        [
            common(
                "$pageview",
                1_795_168_800_000,
                r#"{"$current_url":"https://ket.dev/pricing","$os":"macOS","$lib":"web"}"#,
                "01a1f866 0d00 7a11 9b22 334455667788"
            ),
            common(
                "signup_clicked",
                1_795_168_801_500,
                r#"{"plan":"pro","seats":3,"$os":"macOS","$lib":"web"}"#,
                // The plan's stated derived uuid for e1.
                "01a1f866 12dc 7a11 9b22 334455667789"
            ),
        ]
    );
}

#[test]
fn every_value_type_and_section() {
    let s = strings(&[
        "ev", "i", "f", "b", "t", "u", "s", "q\"uote", "any", "arr", "obj", "anon", "absent",
    ]);
    let uuids = section(UUIDS, &[&[1u8][..], &(0..16).collect::<Vec<u8>>()].concat());
    let fields: [(u8, u8); 10] = [
        (1, INT),
        (2, FLOAT),
        (3, BOOL),
        (4, TIMESTAMP),
        (5, UUID_REF),
        (6, INLINE_STR),
        (12, STR_REF),
        (8, ANY),
        (9, ARRAY),
        (10, OBJECT),
    ];
    let mut schema = vec![1, 0, 10];
    fields.iter().for_each(|&(k, t)| schema.extend([k, t]));
    let ev = [
        vec![0x3f, 0, 0, 12, 0, 1, 0, 0x01, 0x40, 0, 0xbf, 0x03],
        sv(-3),
        1.5f64.to_le_bytes().to_vec(),
        vec![1],
        sv(1500),
        uv(0),
        vec![3, b'x', b'\n', b'y'],
        vec![STR_REF, 7],
        vec![3, NULL, TRUE, ARRAY, 1, INT, 4],
        vec![1, 1, FALSE],
        // extra: a repeat of "i" (dropped, first write wins) and "absent": null
        vec![2, 1, INT, 2, 12, NULL],
        vec![1, 3, TRUE], // set
        vec![0],          // set_once
        vec![1, 4],       // unset
        vec![1, 9, 10],   // groups
    ]
    .concat();
    let b = body(&[
        s,
        uuids,
        section(SCHEMAS, &schema),
        section(EVENTS, &[&[1u8][..], &ev].concat()),
    ]);
    let (events, warnings) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!(warnings, Warnings::default());
    let e = &events[0];
    assert_eq!(
        e.properties,
        r#"{"i":-3,"f":1.5,"b":true,"t":"1970-01-01T00:00:02.500Z","u":"00010203-0405-0607-0809-0a0b0c0d0e0f","s":"x\ny","any":"q\"uote","arr":[null,true,[2]],"obj":{"i":false},"absent":null}"#
    );
    assert_eq!(
        (e.set.as_str(), e.set_once.as_str()),
        (r#"{"b":true}"#, "{}")
    );
    assert_eq!(e.unset, ["t"]);
    assert_eq!(e.groups, [("arr".to_string(), "obj".to_string())]);
    assert_eq!(
        (e.uuid, e.consent, e.anon.as_deref()),
        (std::array::from_fn(|i| i as u8), 0x4001, Some("anon"))
    );
}

/// One schema `ev {k: ty}`, one event with `value` as the field payload, anon = "a".
fn single_field(ty: u8, value: &[u8]) -> Vec<u8> {
    let ev = [&[1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 1][..], value].concat();
    body(&[
        strings(&["ev", "k", "a"]),
        section(SCHEMAS, &[1, 0, 1, 1, ty]),
        section(EVENTS, &ev),
    ])
}

#[test]
fn non_finite_and_out_of_range_values_become_null() {
    let (e, w) = decode_all(&single_field(FLOAT, &f64::NAN.to_le_bytes()), [0; 16]).unwrap();
    assert_eq!(
        (e[0].properties.as_str(), w.non_finite_float),
        (r#"{"k":null}"#, 1)
    );
    let (e, w) = decode_all(&single_field(TIMESTAMP, &sv(i64::MAX)), [0; 16]).unwrap();
    assert_eq!(
        (e[0].properties.as_str(), w.timestamp_out_of_range),
        (r#"{"k":null}"#, 1)
    );
}

#[test]
fn context_keys_are_shadowed_by_event_keys() {
    let ctx = section(CONTEXTS, &[1, 3, 1, STR_REF, 2, 1, STR_REF, 3, 4, INT, 2]);
    let ev = [0, 0, 0, 3, 0, 0, 1, 0, 0, 1, 3];
    let b = body(&[
        strings(&["ev", "k", "ctx", "evt", "n"]),
        ctx,
        section(SCHEMAS, &[1, 0, 1, 1, STR_REF]),
        section(EVENTS, &[&[1][..], &ev].concat()),
    ]);
    let mut batch = decode(&b, [0; 16]).unwrap();
    let mut json = Vec::new();
    batch.context_json(0, &mut json).unwrap();
    assert_eq!(
        json, br#"{"k":"ctx","n":1}"#,
        "a repeated context key keeps its first value"
    );
    let (e, _) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!(e[0].properties, r#"{"k":"evt","n":1}"#);
}

#[test]
fn events_without_distinct_id_are_skipped_but_keep_their_index() {
    let rec = |anon: u8| [0, 0, 0, anon, 0, 0, 0, 0, 0];
    let ev = [&[2][..], &rec(0), &rec(2)].concat();
    let b = body(&[
        strings(&["ev", "a"]),
        section(SCHEMAS, &[1, 0, 0]),
        section(EVENTS, &ev),
    ]);
    let (e, w) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!((e.len(), w.missing_distinct_id), (1, 1));
    assert_eq!(e[0].uuid[15], 1, "derived from event index 1");
}

#[test]
fn nesting_is_capped() {
    let nested = |depth: usize| [[ARRAY, 1].repeat(depth), vec![NULL]].concat();
    assert!(decode_all(&single_field(ANY, &nested(MAX_DEPTH as usize)), [0; 16]).is_ok());
    assert_eq!(
        decode_all(&single_field(ANY, &nested(MAX_DEPTH as usize + 1)), [0; 16]).unwrap_err(),
        Error::InvalidFrame
    );
}

/// 02 §4.14: a string referenced over and over must not expand into GBs of JSON (review bomb).
#[test]
fn output_is_bounded_by_body_size() {
    // under the 64 KiB string limit, so refs expand it whole
    let big = "x".repeat(60_000);
    let s = strings(&["ev", "k", "a", &big]);
    let schema = section(SCHEMAS, &[1, 0, 1, 1, ANY]);
    let refs = |n: usize| [vec![ARRAY], uv(n as u64), [STR_REF, 3].repeat(n)].concat();
    let events = |n: usize, value: &[u8]| {
        let rec = [&[0, 0, 0, 3, 0, 0, 0, 0, 0, 1][..], value].concat();
        section(EVENTS, &[uv(n as u64), rec.repeat(n)].concat())
    };
    let run = |b: &[u8]| decode_all(b, [0; 16]).map(|(e, _)| e.len());

    // 62 KB in; uncapped this wrote 60 MB of properties.
    let bomb = body(&[s.clone(), schema.clone(), events(1, &refs(1000))]);
    assert!(bomb.len() < 63_000);
    assert_eq!(run(&bomb), Err(Error::OutputBudget));
    // The same through a context, rejected while the tables are parsed.
    let ctx = section(CONTEXTS, &[vec![1, 1, 1], refs(1000)].concat());
    let b = body(&[s.clone(), ctx, schema.clone(), events(1, &[NULL])]);
    assert_eq!(run(&b), Err(Error::OutputBudget));
    // 180 KB per event fits the 256 KiB event cap; 40 of them pass 64 × body_len.
    let one = body(&[s.clone(), schema.clone(), events(1, &refs(3))]);
    assert_eq!(run(&one), Ok(1));
    let many = body(&[s, schema, events(40, &refs(3))]);
    assert_eq!(run(&many), Err(Error::OutputBudget));
    // The normal-scheduler budget is 8 × body_len: 12 events of ~180 KB expand ~35× the body.
    let s = strings(&["ev", "k", "a", &big]);
    let mid = body(&[
        s,
        section(SCHEMAS, &[1, 0, 1, 1, ANY]),
        events(12, &refs(3)),
    ]);
    let events_of = |per_byte| {
        let mut batch = decode_with(&mid, [0; 16], None, per_byte).unwrap();
        let mut ev = Event::default();
        let mut n = 0;
        while batch.next_event(&mut ev)? {
            n += 1;
        }
        Ok::<_, Error>(n)
    };
    assert_eq!(
        events_of(NORMAL_OUTPUT_PER_BODY_BYTE),
        Err(Error::OutputBudget)
    );
    assert_eq!(events_of(OUTPUT_PER_BODY_BYTE), Ok(12));
}

#[test]
fn malformed_bodies_are_rejected() {
    use Error::*;
    let ok = single_field(INT, &[2]);
    assert!(decode_all(&ok, [0; 16]).is_ok());
    let s = || strings(&["ev", "k", "a"]);
    let schema = || section(SCHEMAS, &[1, 0, 1, 1, INT]);
    let events = |ev: &[u8]| section(EVENTS, &[&[1][..], ev].concat());
    let rec = [0, 0, 0, 3, 0, 0, 0, 0, 0, 1, 2];
    let cases: Vec<(&str, Vec<u8>, Error)> = vec![
        (
            "reserved section",
            body(&[s(), section(0x06, &[]), schema(), events(&rec)]),
            UnsupportedSection,
        ),
        (
            "section 0",
            body(&[section(0, &[]), s(), schema(), events(&rec)]),
            UnsupportedSection,
        ),
        (
            "repeated section",
            body(&[s(), s(), schema(), events(&rec)]),
            InvalidFrame,
        ),
        (
            "out of order",
            body(&[schema(), s(), events(&rec)]),
            InvalidFrame,
        ),
        ("no schemas", body(&[s(), events(&rec)]), InvalidFrame),
        ("no events", body(&[s(), schema()]), InvalidFrame),
        (
            "invalid utf-8",
            body(&[section(STRINGS, &[1, 1, 0xff]), schema(), events(&rec)]),
            InvalidFrame,
        ),
        (
            "trailing table bytes",
            body(&[s(), section(SCHEMAS, &[1, 0, 1, 1, INT, 0]), events(&rec)]),
            InvalidFrame,
        ),
        (
            "trailing event bytes",
            body(&[s(), schema(), events(&[&rec[..], &[0]].concat())]),
            InvalidFrame,
        ),
        (
            "count over remaining",
            body(&[s(), schema(), section(EVENTS, &[0xff, 0x01])]),
            InvalidFrame,
        ),
        (
            "field type null",
            body(&[s(), section(SCHEMAS, &[1, 0, 1, 1, NULL]), events(&rec)]),
            UnsupportedValue,
        ),
        (
            "65 fields",
            body(&[
                s(),
                section(SCHEMAS, &[&[1, 0, 65][..], &[1, INT].repeat(65)].concat()),
                events(&rec),
            ]),
            InvalidFrame,
        ),
        (
            "head bit 6",
            body(&[s(), schema(), events(&[&[0x40][..], &rec[1..]].concat())]),
            InvalidFrame,
        ),
        (
            "schema index",
            body(&[s(), schema(), events(&[&[0, 1][..], &rec[2..]].concat())]),
            InvalidFrame,
        ),
        (
            "anon ref",
            body(&[
                s(),
                schema(),
                events(&[&rec[..3], &[4], &rec[4..]].concat()),
            ]),
            InvalidFrame,
        ),
        ("bool byte", single_field(BOOL, &[2]), InvalidFrame),
        (
            "value tag 0x0b",
            single_field(ANY, &[0x0b]),
            UnsupportedValue,
        ),
        (
            "value tag 0x10",
            single_field(ANY, &[BOOL, 1]),
            UnsupportedValue,
        ),
        ("string ref", single_field(STR_REF, &[3]), InvalidFrame),
        (
            "uuid ref without UUIDS",
            single_field(UUID_REF, &[0]),
            InvalidFrame,
        ),
    ];
    for (name, b, want) in cases {
        assert_eq!(decode_all(&b, [0; 16]).map(|_| ()), Err(want), "{name}");
    }

    let ext = body(&[s(), schema(), events(&rec), section(0x82, &[0xff, 0xff])]);
    assert!(
        decode_all(&ext, [0; 16]).is_ok(),
        "unknown extension sections are skipped"
    );
    for (name, sec) in [
        ("SDK_STATS not a map", section(0x80, &[0xff, 0xff])),
        ("IDENTITY string ref", section(0x81, &[1, 3, 0])),
        ("IDENTITY token length", section(0x81, &[1, 0, 2, b'x'])),
    ] {
        let b = body(&[s(), schema(), events(&rec), sec]);
        assert_eq!(
            decode_all(&b, [0; 16]).map(|_| ()),
            Err(InvalidFrame),
            "{name}"
        );
    }
}

#[test]
fn every_truncation_of_the_worked_example_fails_cleanly() {
    let body = worked_example();
    for n in 0..body.len() {
        assert!(decode_all(&body[..n], [0; 16]).is_err(), "prefix {n}");
    }
}

#[test]
fn sdk_stats_and_identity_sections() {
    let b = body(&[
        strings(&["ev", "a", "dropped", "user_1"]),
        section(SCHEMAS, &[1, 0, 0]),
        section(EVENTS, &[1, 0, 0, 0, 2, 0, 0, 0, 0, 0]),
        section(0x80, &[1, 2, INT, 6]),
        section(0x81, &[1, 3, 3, b't', b'o', b'k']),
    ]);
    let batch = decode(&b, [0; 16]).unwrap();
    assert_eq!(batch.sdk_stats.as_deref(), Some(&br#"{"dropped":3}"#[..]));
    assert_eq!(batch.identity, [(3, &b"tok"[..])]);
}

/// SPEC §4 table caps and the header event count, rejected before anything is allocated for them.
#[test]
fn table_caps_and_event_count() {
    let schema = || section(SCHEMAS, &[1, 0, 0]);
    let ev = || section(EVENTS, &[1, 0, 0, 0, 2, 0, 0, 0, 0, 0]);
    let with = |names: &[&str], extra: Vec<Vec<u8>>| {
        let mut sections = vec![strings(names), schema(), ev()];
        sections.splice(1..1, extra.iter().filter(|s| s[0] < SCHEMAS).cloned());
        sections.extend(extra.into_iter().filter(|s| s[0] > EVENTS));
        body(&sections)
    };
    let ok = |b: &[u8]| decode_with(b, [0; 16], Some(1), 64).map(|_| ());
    assert_eq!(ok(&with(&["ev", "a", "u"], vec![])), Ok(()));
    // The header count must equal EVENTS, checked when the section header is read.
    let b = with(&["ev", "a", "u"], vec![]);
    assert_eq!(
        decode_with(&b, [0; 16], Some(2), 64).err(),
        Some(Error::InvalidFrame)
    );

    // STRINGS: 65,536 entries pass, 65,537 do not.
    let many = |n: usize| {
        let mut p = uv(n as u64);
        p.extend(vec![0u8; n]);
        body(&[section(STRINGS, &p), schema(), ev()])
    };
    assert_eq!(ok(&many(65_536)), Ok(()));
    assert_eq!(ok(&many(65_537)), Err(Error::InvalidFrame));

    // CONTEXTS: at most one per event.
    let ctx = |n: u64| section(CONTEXTS, &[uv(n), vec![0; n as usize]].concat());
    assert_eq!(ok(&with(&["ev", "a"], vec![ctx(1)])), Ok(()));
    assert_eq!(
        ok(&with(&["ev", "a"], vec![ctx(2)])),
        Err(Error::InvalidFrame)
    );

    // IDENTITY: at most one entry per event, tokens ASCII and at most 4096 bytes.
    let id = |entries: &[(&str, usize)]| {
        let mut p = uv(entries.len() as u64);
        for (token, user) in entries {
            p.extend([*user as u8]);
            p.extend(uv(token.len() as u64));
            p.extend(token.as_bytes());
        }
        section(IDENTITY, &p)
    };
    let names = ["ev", "a", "u"];
    assert_eq!(ok(&with(&names, vec![id(&[("tok", 2)])])), Ok(()));
    assert_eq!(
        ok(&with(&names, vec![id(&[("a", 2), ("b", 2)])])),
        Err(Error::InvalidFrame)
    );
    assert_eq!(
        ok(&with(&names, vec![id(&[(&"x".repeat(4096), 2)])])),
        Ok(())
    );
    assert_eq!(
        ok(&with(&names, vec![id(&[(&"x".repeat(4097), 2)])])),
        Err(Error::InvalidFrame)
    );
    assert_eq!(
        ok(&with(&names, vec![id(&[("é", 2)])])),
        Err(Error::InvalidFrame)
    );
}

#[test]
fn uuid_index_overflow_is_an_error() {
    let t = Tables::default();
    assert_eq!(t.uuid(usize::MAX), Err(Error::InvalidFrame));
    assert_eq!(t.uuid(usize::MAX / 16), Err(Error::InvalidFrame));
}

#[test]
fn frames() {
    let body = worked_example();
    let header = |flags: u8, crc: Option<u32>| {
        let mut h = hex("4b504b 01 00 00 0200");
        h[5] = flags;
        h.extend(hex(BATCH_ID));
        h.extend(1_795_168_805_250u64.to_le_bytes());
        h.extend((body.len() as u32).to_le_bytes());
        h.extend(crc.iter().flat_map(|c| c.to_le_bytes()));
        h
    };
    let frame = [header(0x04, None), body.clone()].concat();
    let f = decode_frame(&frame).unwrap();
    assert_eq!(
        (f.sent_at_ms, f.retry, f.batch.event_count),
        (1_795_168_805_250, true, 2)
    );
    let crc = crc32c(&body);
    assert!(decode_frame(&[header(0x02, Some(crc)), body.clone()].concat()).is_ok());
    let err = |frame: Vec<u8>| decode_frame(&frame).err();
    assert_eq!(
        err([header(0x02, Some(crc ^ 1)), body.clone()].concat()),
        Some(Error::InvalidFrame)
    );
    assert_eq!(
        err([header(0x01, None), body.clone()].concat()),
        Some(Error::UnsupportedDict)
    );
    let mut codec = [header(0, None), body.clone()].concat();
    codec[4] = 3;
    assert_eq!(err(codec), Some(Error::UnsupportedCodec));
    assert_eq!(
        err([header(0, None), body[1..].to_vec()].concat()),
        Some(Error::InvalidFrame)
    );
}

/// 02 §2.2 as on the JSON path: long strings truncated, long keys dropped, 512 keys per map.
#[test]
fn edge_limits_are_warnings() {
    // "x" + 35,000 "é": the 64 KiB cut lands inside a character and backs up one byte
    let long = format!("x{}", "é".repeat(35_000));
    let inline = [uv(long.len() as u64), long.clone().into_bytes()].concat();
    let (e, w) = decode_all(&single_field(INLINE_STR, &inline), [0; 16]).unwrap();
    let v: &str = &e[0].properties[6..e[0].properties.len() - 2];
    assert_eq!((v.len(), w.string_truncated), (65_535, 1));
    assert!(long.starts_with(v));

    let b = body(&[
        strings(&["ev", "k", "a", &long]),
        section(SCHEMAS, &[1, 0, 1, 1, STR_REF]),
        section(EVENTS, &[1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 1, 3]),
    ]);
    let (e, w) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!((e[0].properties.len(), w.string_truncated), (65_535 + 8, 1));

    // a 201-byte key, top level and nested, is dropped with its value
    let key = "q".repeat(201);
    let nested = [&[OBJECT, 2, 3, INT][..], &sv(1), &[4, INT], &sv(2)].concat();
    let b = body(&[
        strings(&["ev", "k", "a", &key, "ok"]),
        section(SCHEMAS, &[1, 0, 3, 3, INT, 4, INT, 1, ANY]),
        section(
            EVENTS,
            &[
                &[1, 0, 0, 0, 3, 0, 0, 0, 0, 0, 7][..],
                &sv(1),
                &sv(2),
                &nested,
            ]
            .concat(),
        ),
    ]);
    let (e, w) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!(e[0].properties, r#"{"ok":2,"k":{"ok":2}}"#);
    assert_eq!(w.key_too_long, 2);

    // 600 extra keys: the first 512 are kept, one warning
    let names: Vec<String> = (0..600).map(|i| format!("p{i}")).collect();
    let mut list = vec!["ev", "k", "a"];
    list.extend(names.iter().map(String::as_str));
    let mut extra = uv(600);
    for i in 0..600u64 {
        extra.extend(uv(3 + i));
        extra.push(INT);
        extra.extend(sv(i as i64));
    }
    let b = body(&[
        strings(&list),
        section(SCHEMAS, &[1, 0, 0]),
        section(
            EVENTS,
            &[&[1, HAS_EXTRA, 0, 0, 3, 0, 0, 0, 0, 0][..], &extra].concat(),
        ),
    ]);
    let (e, w) = decode_all(&b, [0; 16]).unwrap();
    assert_eq!(e[0].properties.matches(':').count(), 512);
    assert!(e[0].properties.ends_with(r#""p511":511}"#));
    assert_eq!(w.properties_truncated, 1);
}
