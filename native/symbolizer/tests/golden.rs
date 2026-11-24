//! Golden outputs per artifact type (06 §2.5.4 risks): each fixture is processed, then frames are symbolicated
//! against the produced cache. Fixtures: tests/fixtures/README.md.
use std::path::{Path, PathBuf};

use ket_symbolizer::{
    InFrame, InStack, Module, OutFrame, ProcessRequest, SymbolicateRequest, Symbolizer,
};

fn fixture(name: &str) -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
        .to_string_lossy()
        .into_owned()
}

fn out_dir(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ket-symbolizer-test-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn process(
    kind: &str,
    input: &str,
    minified: Option<&str>,
    name: &str,
) -> Vec<ket_symbolizer::Output> {
    let s = Symbolizer::new(vec![], 1 << 20);
    let req = ProcessRequest {
        kind: kind.into(),
        input: fixture(input),
        minified: minified.map(fixture),
        output_dir: out_dir(name).to_string_lossy().into_owned(),
    };
    s.process_artifact(&req).expect("processed").outputs
}

fn symbolicate(module: Module, frames: Vec<InFrame>) -> Vec<OutFrame> {
    let s = Symbolizer::new(vec![], 1 << 20);
    let req = SymbolicateRequest {
        deadline_ms: 5_000,
        kind: None,
        modules: vec![module],
        stacktraces: vec![InStack { frames }],
        source_context_lines: 2,
    };
    s.symbolicate(&req)
        .expect("symbolicated")
        .stacktraces
        .remove(0)
        .frames
}

fn module(kind: &str, path: &str, image_addr: Option<&str>) -> Module {
    Module {
        reference: "m0".into(),
        kind: kind.into(),
        path: path.into(),
        image_addr: image_addr.map(str::to_string),
    }
}

#[test]
fn source_map() {
    let outs = process(
        "sourcemap",
        "coupon.min.js.map",
        Some("coupon.min.js"),
        "smc",
    );
    assert_eq!(outs.len(), 1);
    assert_eq!(outs[0].kind, "sourcemapcache");
    assert_eq!(outs[0].features, vec!["sourcemap", "sources"]);

    // `new TypeError(...)` in applyCoupon (line 1, col 56 of the minified file)
    let frames = symbolicate(
        module("sourcemapcache", &outs[0].path, None),
        vec![
            InFrame {
                module_ref: Some("m0".into()),
                lineno: Some(1),
                colno: Some(139),
                ..Default::default()
            },
            InFrame {
                module_ref: Some("m0".into()),
                lineno: Some(1),
                colno: Some(56),
                ..Default::default()
            },
            InFrame {
                module_ref: Some("other".into()),
                lineno: Some(1),
                colno: Some(1),
                ..Default::default()
            },
        ],
    );
    assert_eq!(frames[1].status, "symbolicated");
    assert_eq!(frames[1].function.as_deref(), Some("applyCoupon"));
    assert_eq!(frames[1].filename.as_deref(), Some("src/coupon.ts"));
    assert_eq!(frames[1].lineno, Some(4));
    assert_eq!(
        frames[1].context_line.as_deref(),
        Some(r#"    throw new TypeError("empty coupon");"#)
    );
    assert_eq!(frames[1].pre_context.as_ref().map(Vec::len), Some(2));
    assert_eq!(frames[0].function.as_deref(), Some("checkout"));
    assert_eq!(frames[0].lineno, Some(10));
    assert_eq!(frames[2].status, "missing");
}

fn native(kind: &str, input: &str, name: &str, arch: &str) {
    let outs = process(kind, input, None, name);
    assert_eq!(outs.len(), 1, "{outs:?}");
    let out = &outs[0];
    assert_eq!(out.kind, "symcache");
    assert_eq!(out.arch.as_deref(), Some(arch));
    assert!(out.debug_id.is_some());

    // every function's entry address resolves to that function at its declaration line
    let data = std::fs::read(&out.path).unwrap();
    let cache = symbolic::symcache::SymCache::parse(&data).unwrap();
    let mut entries: Vec<(String, u64)> = cache
        .functions()
        .map(|f| (f.name().to_string(), u64::from(f.entry_pc())))
        .collect();
    entries.sort();
    for (func, line) in [("apply_coupon", 2), ("checkout", 6), ("main", 10)] {
        let pc = entries
            .iter()
            .find(|(n, _)| n.trim_start_matches('_') == func)
            .map(|e| e.1);
        let pc = pc.unwrap_or_else(|| panic!("{func} in {entries:?}"));
        let frames = symbolicate(
            module("symcache", &out.path, Some("0x1000")),
            vec![InFrame {
                module_ref: Some("m0".into()),
                instruction_addr: Some(format!("{:#x}", pc + 0x1000)),
                ..Default::default()
            }],
        );
        assert_eq!(frames.len(), 1, "{frames:?}");
        assert_eq!(
            frames[0]
                .function
                .as_deref()
                .map(|f| f.trim_start_matches('_')),
            Some(func),
            "{frames:?}"
        );
        assert_eq!(frames[0].lineno, Some(line), "{func}: {frames:?}");
        assert_eq!(frames[0].filename.as_deref(), Some("crash.c"));
        println!("{name} {func} entry {pc:#x} debug_id {:?}", out.debug_id);
    }
}

#[test]
fn dsym() {
    native("dsym", "crash.dsym", "dsym", "arm64");
}

#[test]
fn elf() {
    native("elf", "crash.elf", "elf", "x86_64");
}

#[test]
fn breakpad() {
    let outs = process("breakpad", "crash.sym", None, "breakpad");
    assert_eq!(
        outs[0].debug_id.as_deref(),
        Some("d1e3c1a1-b2c3-4d5e-8f90-a1b2c3d4e5f6")
    );
    let frames = symbolicate(
        module("symcache", &outs[0].path, Some("0x400000")),
        vec![
            InFrame {
                module_ref: Some("m0".into()),
                instruction_addr: Some("0x401185".into()),
                caller: true,
                ..Default::default()
            },
            InFrame {
                module_ref: Some("m0".into()),
                instruction_addr: Some("0x40113a".into()),
                ..Default::default()
            },
            InFrame {
                module_ref: Some("m0".into()),
                instruction_addr: Some("0x400100".into()),
                ..Default::default()
            },
        ],
    );
    assert_eq!(frames[0].function.as_deref(), Some("main"));
    assert_eq!(frames[0].lineno, Some(12));
    assert_eq!(frames[1].function.as_deref(), Some("apply_coupon"));
    assert_eq!(frames[1].lineno, Some(4));
    assert_eq!(frames[1].abs_path.as_deref(), Some("/src/crash.c"));
    assert_eq!(frames[2].status, "not_found");
}

#[test]
fn proguard() {
    let outs = process("proguard", "mapping.txt", None, "pg");
    assert_eq!(outs[0].kind, "proguard");
    assert_eq!(outs[0].features, vec!["mapping", "line_info"]);
    let frames = symbolicate(
        module("proguard", &outs[0].path, None),
        vec![
            InFrame {
                module_ref: Some("m0".into()),
                module: Some("a.c".into()),
                function: Some("b".into()),
                lineno: Some(2),
                ..Default::default()
            },
            InFrame {
                module_ref: Some("m0".into()),
                module: Some("a.b".into()),
                function: Some("a".into()),
                lineno: Some(5),
                ..Default::default()
            },
        ],
    );
    let names: Vec<_> = frames
        .iter()
        .map(|f| {
            (
                f.input,
                f.module.clone().unwrap(),
                f.function.clone().unwrap(),
                f.lineno,
                f.inlined,
            )
        })
        .collect();
    assert_eq!(
        names,
        vec![
            (
                0,
                "com.example.shop.Checkout".into(),
                "submit".into(),
                Some(21),
                false
            ),
            (
                1,
                "com.example.shop.CouponService".into(),
                "applyCoupon".into(),
                Some(34),
                false
            ),
            (
                1,
                "com.example.shop.CouponService".into(),
                "validate".into(),
                Some(40),
                true
            ),
        ]
    );
    assert_eq!(frames[0].filename.as_deref(), Some("Checkout.kt"));
}

#[test]
fn rejects_bad_input() {
    let s = Symbolizer::new(vec![PathBuf::from("/nowhere")], 1 << 20);
    let req = ProcessRequest {
        kind: "proguard".into(),
        input: fixture("mapping.txt"),
        minified: None,
        output_dir: "/nowhere/x".into(),
    };
    assert_eq!(s.process_artifact(&req).unwrap_err().status, 400);

    let s = Symbolizer::new(vec![], 1 << 20);
    let req = ProcessRequest {
        kind: "dsym".into(),
        input: fixture("mapping.txt"),
        minified: None,
        output_dir: out_dir("bad").to_string_lossy().into_owned(),
    };
    assert_eq!(
        s.process_artifact(&req).unwrap_err().code,
        "malformed_artifact"
    );
    let req = ProcessRequest {
        kind: "sourcemap".into(),
        input: fixture("coupon.min.js"),
        minified: None,
        output_dir: out_dir("bad2").to_string_lossy().into_owned(),
    };
    assert_eq!(
        s.process_artifact(&req).unwrap_err().code,
        "malformed_artifact"
    );
}
