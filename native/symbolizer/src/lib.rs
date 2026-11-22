//! ket-symbolizer (docs/plan/06 §2.5): symbolication for Ket crash reports, run as a sidecar so malformed or huge
//! debug files can never take the BEAM down. The server passes local file paths only; this process never fetches.
//!
//! - `process_artifact`: a source map (+ its minified file) → SourceMapCache (`.smc`); a native debug file (Mach-O /
//!   dSYM, ELF, PE, PDB, Breakpad, WASM; fat archives give one output per object) → SymCache (`.symc`); a ProGuard /
//!   R8 mapping → ProguardCache (`.pgc`).
//! - `symbolicate`: frames against those caches; inlined frames are expanded in place (oldest call first, as in
//!   the crash payload), each output frame names its `input` frame index.
#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use proguard::{ProguardCache, ProguardMapping, StackFrame};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use symbolic::common::{ByteView, DebugId};
use symbolic::debuginfo::Archive;
use symbolic::demangle::{Demangle, DemangleOptions};
use symbolic::sourcemapcache::{
    ScopeLookupResult, SourceMapCache, SourceMapCacheWriter, SourcePosition,
};
use symbolic::symcache::{SymCache, SymCacheConverter};

/// Bumped when an output cache format changes, so the server reprocesses stored artifacts lazily.
pub const CACHE_FORMAT: u32 = 1;
const MAX_CONTEXT_LINE: usize = 1000;
const MAX_CONTEXT_LINES: usize = 10;

/// A request error: HTTP status, code and message.
#[derive(Debug)]
pub struct Failure {
    pub status: u16,
    pub code: &'static str,
    pub message: String,
}

impl Failure {
    fn bad(message: impl Into<String>) -> Self {
        Failure {
            status: 400,
            code: "bad_request",
            message: message.into(),
        }
    }

    fn malformed(message: impl Into<String>) -> Self {
        Failure {
            status: 422,
            code: "malformed_artifact",
            message: message.into(),
        }
    }

    fn io(path: &Path, e: io::Error) -> Self {
        let status = if e.kind() == io::ErrorKind::NotFound {
            404
        } else {
            500
        };
        Failure {
            status,
            code: "io_error",
            message: format!("{}: {e}", path.display()),
        }
    }

    pub fn body(&self) -> Value {
        json!({"error": {"code": self.code, "message": self.message}})
    }
}

/// Shared state: the directories paths must live under and a byte cache of recently read cache files.
pub struct Symbolizer {
    allow: Vec<PathBuf>,
    cache: Mutex<FileCache>,
}

struct FileCache {
    max_bytes: usize,
    bytes: usize,
    tick: u64,
    files: HashMap<PathBuf, (Arc<ByteView<'static>>, u64)>,
}

impl Symbolizer {
    /// `allow`: every input/output path must be under one of these (empty: any absolute path).
    pub fn new(allow: Vec<PathBuf>, cache_bytes: usize) -> Self {
        Symbolizer {
            allow,
            cache: Mutex::new(FileCache {
                max_bytes: cache_bytes,
                bytes: 0,
                tick: 0,
                files: HashMap::new(),
            }),
        }
    }

    fn check_path(&self, raw: &str) -> Result<PathBuf, Failure> {
        let path = PathBuf::from(raw);
        let clean = path.is_absolute()
            && path
                .components()
                .all(|c| !matches!(c, Component::ParentDir));
        if !clean {
            return Err(Failure::bad(format!(
                "path {raw:?} must be absolute without '..'"
            )));
        }
        if !self.allow.is_empty() && !self.allow.iter().any(|a| path.starts_with(a)) {
            return Err(Failure::bad(format!(
                "path {raw:?} is outside the allowed directories"
            )));
        }
        Ok(path)
    }

    // mmapped, not read: a 2 GiB debug file must not land on this process's heap (06 §2.5.2)
    fn read(&self, raw: &str) -> Result<ByteView<'static>, Failure> {
        let path = self.check_path(raw)?;
        ByteView::open(&path).map_err(|e| Failure::io(&path, e))
    }

    // cache files are immutable once written (the server names them by content), so caching by path is safe
    fn cached(&self, raw: &str) -> Result<Arc<ByteView<'static>>, Failure> {
        let path = self.check_path(raw)?;
        let mut c = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        c.tick += 1;
        let tick = c.tick;
        if let Some((view, t)) = c.files.get_mut(&path) {
            *t = tick;
            return Ok(view.clone());
        }
        drop(c);
        // mmapped: the page cache holds hot caches, not this process's heap (06 §2.5.2)
        let view = Arc::new(ByteView::open(&path).map_err(|e| Failure::io(&path, e))?);
        let mut c = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        c.bytes += view.len();
        // two threads that missed the same path both mapped it: keep the accounting exact
        if let Some((old, _)) = c.files.insert(path, (view.clone(), tick)) {
            c.bytes -= old.len();
        }
        while c.bytes > c.max_bytes && c.files.len() > 1 {
            let oldest = c
                .files
                .iter()
                .min_by_key(|(_, (_, t))| *t)
                .map(|(k, _)| k.clone());
            if let Some(k) = oldest
                && let Some((v, _)) = c.files.remove(&k)
            {
                c.bytes -= v.len();
            }
        }
        Ok(view)
    }
}

// -- process-artifact

#[derive(Deserialize)]
struct MapMeta {
    #[serde(rename = "debugId", default)]
    debug_id_camel: Option<Value>,
    #[serde(default)]
    debug_id: Option<Value>,
    #[serde(rename = "sourcesContent", default)]
    sources_content: Option<Vec<serde::de::IgnoredAny>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProcessRequest {
    #[serde(rename = "type")]
    pub kind: String,
    pub input: String,
    /// the minified JS file of a source map (improves function names via scopes); optional
    #[serde(default)]
    pub minified: Option<String>,
    pub output_dir: String,
}

#[derive(Serialize, Debug, PartialEq)]
pub struct Output {
    #[serde(rename = "type")]
    pub kind: &'static str,
    pub path: String,
    pub debug_id: Option<String>,
    pub code_id: Option<String>,
    pub arch: Option<String>,
    pub file_format: Option<String>,
    pub features: Vec<&'static str>,
    pub size_bytes: u64,
}

#[derive(Serialize, Debug)]
pub struct ProcessResponse {
    pub outputs: Vec<Output>,
    pub cache_format: u32,
}

impl Symbolizer {
    pub fn process_artifact(&self, req: &ProcessRequest) -> Result<ProcessResponse, Failure> {
        let out_dir = self.check_path(&req.output_dir)?;
        fs::create_dir_all(&out_dir).map_err(|e| Failure::io(&out_dir, e))?;
        let data = self.read(&req.input)?;
        let outputs = match req.kind.as_str() {
            "sourcemap" => vec![self.sourcemap(&data, req.minified.as_deref(), &out_dir)?],
            "proguard" => vec![proguard_cache(&data, &out_dir)?],
            "dsym" | "macho" | "elf" | "pe" | "pdb" | "breakpad" | "wasm" | "native" => {
                native_caches(&data, &out_dir)?
            }
            other => return Err(Failure::bad(format!("unknown artifact type {other:?}"))),
        };
        Ok(ProcessResponse {
            outputs,
            cache_format: CACHE_FORMAT,
        })
    }

    fn sourcemap(
        &self,
        data: &[u8],
        minified: Option<&str>,
        out_dir: &Path,
    ) -> Result<Output, Failure> {
        let map = std::str::from_utf8(data)
            .map_err(|_| Failure::malformed("the source map is not UTF-8"))?;
        // only the few fields needed: a serde_json::Value of a big map would cost several times its size
        let parsed: MapMeta = serde_json::from_str(map)
            .map_err(|e| Failure::malformed(format!("source map: {e}")))?;
        let debug_id = [&parsed.debug_id_camel, &parsed.debug_id]
            .into_iter()
            .find_map(|v| v.as_ref().and_then(Value::as_str))
            .and_then(|s| s.parse::<DebugId>().ok())
            .map(|d| d.to_string());
        let view;
        let source = match minified {
            Some(p) => {
                view = self.read(p)?;
                std::str::from_utf8(&view)
                    .map_err(|_| Failure::malformed("the minified file is not UTF-8"))?
            }
            None => "",
        };
        let writer = SourceMapCacheWriter::new(source, map)
            .map_err(|e| Failure::malformed(format!("source map: {e}")))?;
        let mut buf = Vec::new();
        writer
            .serialize(&mut buf)
            .map_err(|e| Failure::malformed(e.to_string()))?;
        let has_sources = parsed.sources_content.is_some_and(|a| !a.is_empty());
        let mut features = vec!["sourcemap"];
        if has_sources {
            features.push("sources");
        }
        let path = write_output(out_dir, &format!("{}.smc", hex_digest(&buf)), &buf)?;
        Ok(Output {
            kind: "sourcemapcache",
            path,
            debug_id,
            code_id: None,
            arch: None,
            file_format: Some("sourcemap".into()),
            features,
            size_bytes: buf.len() as u64,
        })
    }
}

fn proguard_cache(data: &[u8], out_dir: &Path) -> Result<Output, Failure> {
    let mapping = ProguardMapping::new(data);
    if !mapping.is_valid() {
        return Err(Failure::malformed("not a ProGuard/R8 mapping file"));
    }
    let mut buf = Vec::new();
    ProguardCache::write(&mapping, &mut buf).map_err(|e| Failure::malformed(e.to_string()))?;
    let uuid = mapping.uuid().to_string();
    let mut features = vec!["mapping"];
    if mapping.has_line_info() {
        features.push("line_info");
    }
    let path = write_output(out_dir, &format!("{uuid}.pgc"), &buf)?;
    Ok(Output {
        kind: "proguard",
        path,
        debug_id: Some(uuid),
        code_id: None,
        arch: None,
        file_format: Some("proguard".into()),
        features,
        size_bytes: buf.len() as u64,
    })
}

fn native_caches(data: &[u8], out_dir: &Path) -> Result<Vec<Output>, Failure> {
    let archive =
        Archive::parse(data).map_err(|e| Failure::malformed(format!("debug file: {e}")))?;
    let mut outputs = Vec::new();
    for object in archive.objects() {
        let object = object.map_err(|e| Failure::malformed(format!("debug file object: {e}")))?;
        let mut converter = SymCacheConverter::new();
        converter
            .process_object(&object)
            .map_err(|e| Failure::malformed(format!("debug info: {e}")))?;
        let mut buf = Vec::new();
        converter
            .serialize(&mut buf)
            .map_err(|e| Failure::malformed(e.to_string()))?;
        let debug_id = object.debug_id();
        let mut features = Vec::new();
        if object.has_symbols() {
            features.push("symtab");
        }
        if object.has_debug_info() {
            features.push("debug");
        }
        if object.has_unwind_info() {
            features.push("unwind");
        }
        if object.has_sources() {
            features.push("sources");
        }
        let name = format!("{}-{}.symc", debug_id.breakpad(), object.arch().name());
        let path = write_output(out_dir, &name, &buf)?;
        outputs.push(Output {
            kind: "symcache",
            path,
            debug_id: Some(debug_id.to_string()),
            code_id: object.code_id().map(|c| c.to_string()),
            arch: Some(object.arch().name().to_string()),
            file_format: Some(object.file_format().name().to_string()),
            features,
            size_bytes: buf.len() as u64,
        });
    }
    if outputs.is_empty() {
        return Err(Failure::malformed("the debug file holds no objects"));
    }
    Ok(outputs)
}

fn write_output(dir: &Path, name: &str, data: &[u8]) -> Result<String, Failure> {
    let path = dir.join(name);
    // write then rename, so a reader never sees half a cache
    let tmp = dir.join(format!(".{name}.tmp"));
    fs::write(&tmp, data).map_err(|e| Failure::io(&tmp, e))?;
    fs::rename(&tmp, &path).map_err(|e| Failure::io(&path, e))?;
    Ok(path.to_string_lossy().into_owned())
}

// FNV-1a 64: a content name for the cache file, not a security boundary
fn hex_digest(data: &[u8]) -> String {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for b in data {
        h ^= u64::from(*b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{h:016x}{:08x}", data.len())
}

// -- symbolicate

#[derive(Deserialize)]
pub struct Module {
    #[serde(rename = "ref")]
    pub reference: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub path: String,
    #[serde(default)]
    pub image_addr: Option<String>,
}

#[derive(Deserialize, Default)]
pub struct InFrame {
    #[serde(default)]
    pub module_ref: Option<String>,
    #[serde(default)]
    pub lineno: Option<u32>,
    #[serde(default)]
    pub colno: Option<u32>,
    #[serde(default)]
    pub function: Option<String>,
    /// JVM: the (obfuscated) class name
    #[serde(default)]
    pub module: Option<String>,
    #[serde(default)]
    pub filename: Option<String>,
    #[serde(default)]
    pub instruction_addr: Option<String>,
    /// native: a return address (every frame but the crashing one); looked up at addr - 1
    #[serde(default)]
    pub caller: bool,
}

#[derive(Deserialize)]
pub struct InStack {
    pub frames: Vec<InFrame>,
}

#[derive(Deserialize)]
pub struct SymbolicateRequest {
    #[serde(default = "default_deadline")]
    pub deadline_ms: u64,
    #[serde(default)]
    pub kind: Option<String>,
    pub modules: Vec<Module>,
    pub stacktraces: Vec<InStack>,
    #[serde(default = "default_context")]
    pub source_context_lines: usize,
}

fn default_deadline() -> u64 {
    25_000
}

fn default_context() -> usize {
    5
}

#[derive(Serialize, Default, Debug, Clone, PartialEq)]
pub struct OutFrame {
    pub input: usize,
    pub status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub function: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub module: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filename: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub abs_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lineno: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub colno: Option<u32>,
    pub inlined: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pre_context: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context_line: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub post_context: Option<Vec<String>>,
}

#[derive(Serialize, Debug)]
pub struct OutStack {
    pub frames: Vec<OutFrame>,
}

#[derive(Serialize, Debug)]
pub struct SymbolicateResponse {
    pub stacktraces: Vec<OutStack>,
    pub timings_us: Value,
}

enum Loaded<'a> {
    Smc(SourceMapCache<'a>),
    Sym(SymCache<'a>, u64),
    Pg(ProguardCache<'a>),
    Broken,
}

impl Symbolizer {
    pub fn symbolicate(&self, req: &SymbolicateRequest) -> Result<SymbolicateResponse, Failure> {
        let started = Instant::now();
        let deadline = started + Duration::from_millis(req.deadline_ms.min(120_000));
        let context = req.source_context_lines.min(MAX_CONTEXT_LINES);
        if let Some(k) = &req.kind
            && !["js", "native", "jvm"].contains(&k.as_str())
        {
            return Err(Failure::bad(format!("unknown kind {k:?}")));
        }

        // read every module first; the parsed views below borrow these bytes
        let mut bytes: Vec<(&Module, Option<Arc<ByteView<'static>>>)> = Vec::new();
        for m in &req.modules {
            if !["sourcemapcache", "symcache", "proguard"].contains(&m.kind.as_str()) {
                return Err(Failure::bad(format!("unknown module type {:?}", m.kind)));
            }
            bytes.push((m, self.cached(&m.path).ok()));
        }
        let mut modules: HashMap<&str, Loaded<'_>> = HashMap::new();
        for (m, data) in &bytes {
            let loaded = match data.as_deref() {
                None => Loaded::Broken,
                Some(d) => load(m, d),
            };
            modules.insert(m.reference.as_str(), loaded);
        }

        let stacktraces = req
            .stacktraces
            .iter()
            .map(|st| {
                let mut out = Vec::with_capacity(st.frames.len());
                for (i, f) in st.frames.iter().enumerate() {
                    if Instant::now() > deadline {
                        out.push(OutFrame {
                            input: i,
                            status: "timeout",
                            ..Default::default()
                        });
                        continue;
                    }
                    let module = f.module_ref.as_deref().and_then(|r| modules.get(r));
                    out.extend(frame(i, f, module, context));
                }
                OutStack { frames: out }
            })
            .collect();

        Ok(SymbolicateResponse {
            stacktraces,
            timings_us: json!({"total": started.elapsed().as_micros() as u64}),
        })
    }
}

fn load<'a>(m: &Module, data: &'a [u8]) -> Loaded<'a> {
    match m.kind.as_str() {
        "sourcemapcache" => SourceMapCache::parse(data)
            .map(Loaded::Smc)
            .unwrap_or(Loaded::Broken),
        "symcache" => {
            let base = m.image_addr.as_deref().and_then(parse_addr).unwrap_or(0);
            SymCache::parse(data)
                .map(|c| Loaded::Sym(c, base))
                .unwrap_or(Loaded::Broken)
        }
        _ => ProguardCache::parse(data)
            .map(Loaded::Pg)
            .unwrap_or(Loaded::Broken),
    }
}

fn frame(i: usize, f: &InFrame, module: Option<&Loaded<'_>>, context: usize) -> Vec<OutFrame> {
    let miss = |status| {
        vec![OutFrame {
            input: i,
            status,
            ..Default::default()
        }]
    };
    let frames = match module {
        None => return miss("missing"),
        Some(Loaded::Broken) => return miss("malformed"),
        Some(Loaded::Smc(c)) => js_frame(i, f, c, context),
        Some(Loaded::Sym(c, base)) => native_frames(i, f, c, *base),
        Some(Loaded::Pg(c)) => jvm_frames(i, f, c),
    };
    if frames.is_empty() {
        miss("not_found")
    } else {
        frames
    }
}

fn js_frame(i: usize, f: &InFrame, cache: &SourceMapCache<'_>, context: usize) -> Vec<OutFrame> {
    let (Some(line), Some(col)) = (f.lineno, f.colno) else {
        return vec![];
    };
    if line == 0 || col == 0 {
        return vec![];
    }
    let Some(loc) = cache.lookup(SourcePosition::new(line - 1, col - 1)) else {
        return vec![];
    };
    let function = match loc.scope() {
        ScopeLookupResult::NamedScope(name) => Some(name.to_string()),
        ScopeLookupResult::AnonymousScope => Some("<anonymous>".to_string()),
        ScopeLookupResult::Unknown => loc
            .name()
            .map(str::to_string)
            .or_else(|| f.function.clone()),
    };
    let mut out = OutFrame {
        input: i,
        status: "symbolicated",
        function,
        filename: loc.file_name().map(str::to_string),
        abs_path: loc.file_name().map(str::to_string),
        lineno: Some(loc.line() + 1),
        colno: Some(loc.column() + 1),
        ..Default::default()
    };
    if context > 0
        && let Some(file) = loc.file()
    {
        let at = loc.line() as usize;
        let line_at = |n: usize| file.line(n).map(clip);
        if let Some(current) = line_at(at) {
            out.pre_context = Some(
                (at.saturating_sub(context)..at)
                    .filter_map(line_at)
                    .collect(),
            );
            out.context_line = Some(current);
            out.post_context = Some((at + 1..=at + context).filter_map(line_at).collect());
        }
    }
    vec![out]
}

fn clip(line: &str) -> String {
    let line = line.trim_end_matches(['\r', '\n']);
    if line.len() <= MAX_CONTEXT_LINE {
        return line.to_string();
    }
    let mut end = MAX_CONTEXT_LINE;
    while !line.is_char_boundary(end) {
        end -= 1;
    }
    line[..end].to_string()
}

fn native_frames(i: usize, f: &InFrame, cache: &SymCache<'_>, base: u64) -> Vec<OutFrame> {
    let Some(addr) = f.instruction_addr.as_deref().and_then(parse_addr) else {
        return vec![];
    };
    let Some(mut rel) = addr.checked_sub(base) else {
        return vec![];
    };
    if f.caller && rel > 0 {
        rel -= 1;
    }
    // innermost first; reversed so the outer (real) frame comes first, oldest call first like the payload
    let locs: Vec<_> = cache.lookup(rel).collect();
    locs.into_iter()
        .rev()
        .enumerate()
        .map(|(k, loc)| {
            let func = loc.function();
            let name = func.name_for_demangling();
            let demangled = name.try_demangle(DemangleOptions::name_only()).into_owned();
            let file = loc.file().map(|f| f.full_path());
            OutFrame {
                input: i,
                status: "symbolicated",
                function: Some(demangled),
                filename: file
                    .as_deref()
                    .map(|p| p.rsplit('/').next().unwrap_or(p).to_string()),
                abs_path: file,
                lineno: Some(loc.line()).filter(|l| *l > 0),
                inlined: k > 0,
                ..Default::default()
            }
        })
        .collect()
}

fn jvm_frames(i: usize, f: &InFrame, cache: &ProguardCache<'_>) -> Vec<OutFrame> {
    let (Some(class), Some(method)) = (f.module.as_deref(), f.function.as_deref()) else {
        return vec![];
    };
    let line = f.lineno.unwrap_or(0) as usize;
    let input = match f.filename.as_deref() {
        Some(file) => StackFrame::with_file(class, method, line, file),
        None => StackFrame::new(class, method, line),
    };
    let remapped: Vec<_> = cache.remap_frame(&input).collect();
    if remapped.is_empty() {
        // a class-only match still names the class
        return match cache.remap_class(class) {
            Some(c) => vec![OutFrame {
                input: i,
                status: "symbolicated",
                module: Some(c.to_string()),
                function: Some(method.to_string()),
                lineno: f.lineno,
                ..Default::default()
            }],
            None => vec![],
        };
    }
    // top to bottom (innermost first) → oldest call first
    remapped
        .into_iter()
        .rev()
        .enumerate()
        .map(|(k, fr)| OutFrame {
            input: i,
            status: "symbolicated",
            module: Some(fr.class().to_string()),
            function: Some(fr.method().to_string()),
            filename: fr.file().map(str::to_string),
            lineno: fr.line().map(|l| l as u32).filter(|l| *l > 0),
            inlined: k > 0,
            ..Default::default()
        })
        .collect()
}

fn parse_addr(s: &str) -> Option<u64> {
    match s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        Some(hex) => u64::from_str_radix(hex, 16).ok(),
        None => s.parse().ok(),
    }
}
