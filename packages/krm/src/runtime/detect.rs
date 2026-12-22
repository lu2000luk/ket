//! Which processes are language runtimes (26 §6.1). Detection only looks at names, markers and executable files; it
//! never attaches to a process.

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde_json::{Value, json};

use super::procs::Proc;
use super::{dotnet, jvm};
use crate::config::runtimes::Runtime;

/// The runtime of a program by its file name.
pub fn by_name(program: &str) -> Option<Runtime> {
    let n = program.to_ascii_lowercase();
    let n = n.strip_suffix(".exe").unwrap_or(&n);
    // `python3.12`, `ruby3.3`, `php-fpm8.4`
    let versioned = |base: &str| {
        n.strip_prefix(base).is_some_and(|r| r.chars().all(|c| c.is_ascii_digit() || matches!(c, '.' | '-' | 't')))
    };
    Some(match n {
        "java" | "javaw" => Runtime::Java,
        "node" | "nodejs" => Runtime::Node,
        "beam.smp" | "beam" | "erl" | "werl" => Runtime::Beam,
        "dotnet" => Runtime::Dotnet,
        "bun" => Runtime::Bun,
        "deno" => Runtime::Deno,
        _ if versioned("python") || versioned("pythonw") || versioned("pypy") => Runtime::Python,
        _ if versioned("ruby") => Runtime::Ruby,
        _ if versioned("php-fpm") || versioned("php") && n.contains("fpm") => Runtime::Php,
        _ => return None,
    })
}

/// `python3.12` → `3.12`, where the name says it.
fn version_in_name(program: &str) -> Option<String> {
    let n = program.trim_end_matches(".exe");
    let at = n.find(|c: char| c.is_ascii_digit())?;
    let v = &n[at..];
    (v.contains('.') && v.chars().all(|c| c.is_ascii_digit() || c == '.')).then(|| v.to_string())
}

/// Remembers which executables are Go binaries, so each file is opened once.
#[derive(Default)]
pub struct Detector {
    go: HashMap<PathBuf, (Option<SystemTime>, Option<String>)>,
}

impl Detector {
    fn go_version(&mut self, p: &Proc) -> Option<String> {
        let exe = PathBuf::from(p.exe.as_deref()?);
        // the link opens the running file even when it lives in a container or was replaced
        let link = PathBuf::from(format!("/proc/{}/exe", p.pid));
        let path = if cfg!(target_os = "linux") && link.exists() { &link } else { &exe };
        let mtime = std::fs::metadata(path).and_then(|m| m.modified()).ok();
        if let Some((seen, v)) = self.go.get(&exe)
            && *seen == mtime
        {
            return v.clone();
        }
        let v = File::open(path).ok().and_then(|mut f| go_buildinfo(&mut f).ok().flatten());
        self.go.insert(exe, (mtime, v.clone()));
        v
    }

    /// The runtimes among `procs`, as the status inventory lists them.
    pub fn detect(&mut self, procs: &[Proc], root: &Path) -> Vec<Value> {
        let dotnet = dotnet::endpoints(root);
        let perf = jvm::perf_files(root);
        let mut out = Vec::new();
        for p in procs {
            let program = p.program();
            let named = by_name(program).or_else(|| by_name(&p.name));
            // a file older than the process is left from a JVM that crashed under the same pid
            let hs = perf.get(&p.pid).filter(|(_, t)| *t + 2 >= p.start).map(|(f, _)| f.clone());
            let hs = hs.or_else(|| (named == Some(Runtime::Java)).then(|| jvm::perf_file(root, p.pid, None)).flatten());
            let (runtime, version) = if let Some(r) = named {
                // one entry for a PHP-FPM pool, not one per worker
                if r == Runtime::Php && procs.iter().any(|q| Some(q.pid) == p.parent && by_name(q.program()) == Some(r))
                {
                    continue;
                }
                let v = match r {
                    Runtime::Java => hs.as_deref().and_then(jvm::version),
                    _ => version_in_name(program),
                };
                (r, v)
            } else if hs.is_some() {
                (Runtime::Java, hs.as_deref().and_then(jvm::version))
            } else if dotnet.contains_key(&p.pid) {
                (Runtime::Dotnet, None)
            } else if let Some(v) = self.go_version(p) {
                (Runtime::Go, Some(v))
            } else {
                continue;
            };
            let methods: Vec<&str> = runtime.methods().iter().map(|m| m.as_str()).collect();
            let mut v = json!({
                "runtime": runtime.as_str(),
                "process.pid": p.pid,
                "exe": p.exe.as_deref().unwrap_or(program),
                "methods": methods,
            });
            if let Some(ver) = version {
                v["version"] = ver.into();
            }
            out.push(v);
        }
        self.go.retain(|path, _| procs.iter().any(|p| p.exe.as_deref().is_some_and(|e| Path::new(e) == path)));
        out
    }
}

/// Largest list a report carries: the server takes 256 KiB with the rest of the inventory.
pub const MAX_LIST: usize = 64 << 10;

/// As much of `found` as fits `max` bytes, one of every program first, so a pool of workers hides nothing else.
pub fn limit(found: Vec<Value>, max: usize) -> Vec<Value> {
    let size = |r: &Value| r.to_string().len() + 1;
    if found.iter().map(size).sum::<usize>() <= max {
        return found;
    }
    let mut seen = HashSet::new();
    let (mut out, rest): (Vec<_>, Vec<_>) =
        found.into_iter().partition(|r| seen.insert((r["runtime"].to_string(), r["exe"].to_string())));
    out.extend(rest);
    let mut left = max;
    out.retain(|r| {
        let fits = size(r) <= left;
        left -= if fits { size(r) } else { 0 };
        fits
    });
    out
}

const GO_MAGIC: &[u8] = b"\xff Go buildinf:";
/// How much of the first data section is searched for the build info (what Go's own `debug/buildinfo` reads).
const GO_SEARCH: u64 = 1 << 20;
/// Largest table read from an executable's header: its sizes are whatever the file says.
const MAX_TABLE: u64 = 1 << 20;

fn read_at(f: &mut (impl Read + Seek), at: u64, len: usize) -> io::Result<Vec<u8>> {
    f.seek(SeekFrom::Start(at))?;
    let mut buf = Vec::with_capacity(len);
    f.take(len as u64).read_to_end(&mut buf)?;
    Ok(buf)
}

/// Bounds-checked integers of an executable header.
struct Hdr<'a>(&'a [u8], bool);

impl Hdr<'_> {
    fn n(&self, at: usize, len: usize) -> Option<u64> {
        let b = self.0.get(at..at.checked_add(len)?)?;
        let fold = |acc: u64, b: &u8| acc << 8 | u64::from(*b);
        Some(if self.1 { b.iter().fold(0, fold) } else { b.iter().rev().fold(0, fold) })
    }
}

/// The Go version a binary was built with (`1.26.4`), from the `.go.buildinfo` section of an ELF, Mach-O or PE file;
/// `None` for anything else.
pub fn go_buildinfo(f: &mut (impl Read + Seek)) -> io::Result<Option<String>> {
    let head = read_at(f, 0, 4096)?;
    let Some((at, len)) = go_section(f, &head)? else { return Ok(None) };
    let data = read_at(f, at, len.min(GO_SEARCH) as usize)?;
    // the header is 16-byte aligned
    let Some(b) = data.chunks(16).position(|c| c.starts_with(GO_MAGIC)).map(|i| &data[i * 16..]) else {
        return Ok(None);
    };
    // Go 1.18+ (flag 2): the version follows the 32-byte header, its length in front as a varint
    if b.get(15).is_some_and(|flags| flags & 2 != 0) {
        let len = b.get(32).copied().unwrap_or(0) as usize;
        if let Some(v) = b.get(33..33 + len).and_then(|v| std::str::from_utf8(v).ok()) {
            return Ok(Some(v.strip_prefix("go").unwrap_or(v).to_string()));
        }
    }
    // older binaries hold a pointer to it
    Ok(Some(String::new()))
}

/// File offset and size of the section to search.
fn go_section(f: &mut (impl Read + Seek), head: &[u8]) -> io::Result<Option<(u64, u64)>> {
    match head.get(..4) {
        Some(b"\x7fELF") => elf_section(f, head),
        Some(b"\xcf\xfa\xed\xfe") => {
            let h = Hdr(head, false);
            let size = h.n(20, 4).unwrap_or(0).min(1 << 20) as usize;
            Ok(macho_section(&read_at(f, 32, size)?, h.n(16, 4).unwrap_or(0)))
        }
        Some([b'M', b'Z', ..]) => {
            let pe = Hdr(head, false).n(0x3c, 4).unwrap_or(0);
            let coff = read_at(f, pe, 24)?;
            if !coff.starts_with(b"PE\0\0") {
                return Ok(None);
            }
            let h = Hdr(&coff, false);
            let (count, opt) = (h.n(6, 2).unwrap_or(0), h.n(20, 2).unwrap_or(0));
            let table = read_at(f, pe + 24 + opt, count as usize * 40)?;
            // PE files have no section of that name: Go puts the build info at the start of the first writable one
            Ok(table.as_chunks::<40>().0.iter().find_map(|s| {
                let s = Hdr(s, false);
                let (size, at, flags) = (s.n(16, 4)?, s.n(20, 4)?, s.n(36, 4)?);
                (at != 0 && size != 0 && flags & 0x8000_0000 != 0).then_some((at, size))
            }))
        }
        _ => Ok(None),
    }
}

fn elf_section(f: &mut (impl Read + Seek), head: &[u8]) -> io::Result<Option<(u64, u64)>> {
    let (wide, big) = (head.get(4) == Some(&2), head.get(5) == Some(&2));
    let h = Hdr(head, big);
    let word = if wide { 8 } else { 4 };
    let fields = || {
        let at = h.n(if wide { 40 } else { 32 }, word)?;
        let tail = if wide { 58 } else { 46 };
        Some((at, h.n(tail, 2)?, h.n(tail + 2, 2)?, h.n(tail + 4, 2)?))
    };
    let Some((shoff, entsize, count, names)) = fields() else { return Ok(None) };
    if shoff == 0 || entsize < 40 || names >= count {
        return Ok(None);
    }
    let table = read_at(f, shoff, (entsize * count).min(MAX_TABLE) as usize)?;
    let section = |i: usize| {
        let s = Hdr(table.get(i * entsize as usize..)?, big);
        let at = if wide { 24 } else { 16 };
        Some((s.n(0, 4)? as usize, s.n(at, word)?, s.n(at + word, word)?))
    };
    let Some((_, at, len)) = section(names as usize) else { return Ok(None) };
    let strings = read_at(f, at, len.min(1 << 20) as usize)?;
    Ok((0..count as usize).filter_map(section).find_map(|(name, at, len)| {
        strings.get(name..).is_some_and(|s| s.starts_with(b".go.buildinfo\0")).then_some((at, len))
    }))
}

fn macho_section(cmds: &[u8], count: u64) -> Option<(u64, u64)> {
    let h = Hdr(cmds, false);
    let mut at = 0usize;
    for _ in 0..count {
        let (cmd, size) = (h.n(at, 4)?, h.n(at + 4, 4)? as usize);
        // LC_SEGMENT_64: 72 bytes, then 80 per section
        if cmd == 0x19 {
            for s in 0..h.n(at + 64, 4)? as usize {
                let sec = at + 72 + s * 80;
                if cmds.get(sec..sec + 16)?.starts_with(b"__go_buildinfo\0") {
                    return Some((h.n(sec + 48, 4)?, h.n(sec + 40, 8)?));
                }
            }
        }
        at = at.checked_add(size.max(8))?;
    }
    None
}

/// `--inspect[-brk][=[host:]port]` of a Node.js command line, as `host:port`.
pub fn inspect_address(cmdline: &[String]) -> Option<String> {
    let arg = cmdline.iter().find(|a| a.starts_with("--inspect") && !a.starts_with("--inspect-port"))?;
    let value = arg.split_once('=').map(|(_, v)| v).unwrap_or("");
    let (host, port) = match value.rsplit_once(':') {
        Some((h, p)) => (h, p),
        None if value.chars().all(|c| c.is_ascii_digit()) => ("", value),
        None => (value, ""),
    };
    // port 0 picks a random one, which only the process's own output names
    let port = if port.is_empty() { "9229" } else { port };
    let host = if matches!(host, "" | "0.0.0.0" | "[::]") { "127.0.0.1" } else { host };
    (port != "0").then(|| format!("{host}:{port}"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn programs_by_name() {
        for (n, want) in [
            ("java", Some(Runtime::Java)),
            ("node.exe", Some(Runtime::Node)),
            ("python3.13", Some(Runtime::Python)),
            ("python3.13t", Some(Runtime::Python)),
            ("pythonesque", None),
            ("beam.smp", Some(Runtime::Beam)),
            ("ruby3.3", Some(Runtime::Ruby)),
            ("php-fpm8.4", Some(Runtime::Php)),
            ("php-fpm", Some(Runtime::Php)),
            ("php", None),
            ("Bun", Some(Runtime::Bun)),
            ("deno", Some(Runtime::Deno)),
            ("bash", None),
        ] {
            assert_eq!(by_name(n), want, "{n}");
        }
        assert_eq!(version_in_name("python3.13").as_deref(), Some("3.13"));
        assert_eq!(version_in_name("node"), None);
    }

    fn info(version: &str) -> Vec<u8> {
        let mut b = GO_MAGIC.to_vec();
        b.extend([8, 2]);
        b.resize(32, 0);
        b.push(version.len() as u8);
        b.extend(version.as_bytes());
        b
    }

    fn put(b: &mut Vec<u8>, at: usize, bytes: &[u8]) {
        if b.len() < at + bytes.len() {
            b.resize(at + bytes.len(), 0);
        }
        b[at..at + bytes.len()].copy_from_slice(bytes);
    }

    /// A 64-bit ELF file with the section names table and the build info section.
    fn elf() -> Vec<u8> {
        let mut b = b"\x7fELF\x02\x01".to_vec();
        put(&mut b, 40, &0x100u64.to_le_bytes()); // section headers
        put(&mut b, 58, &64u16.to_le_bytes());
        put(&mut b, 60, &3u16.to_le_bytes());
        put(&mut b, 62, &1u16.to_le_bytes());
        let names = b"\0.shstrtab\0.go.buildinfo\0";
        for (i, (name, at, len)) in
            [(0u32, 0u64, 0u64), (1, 0x300, names.len() as u64), (11, 0x400, 64)].iter().enumerate()
        {
            put(&mut b, 0x100 + i * 64, &name.to_le_bytes());
            put(&mut b, 0x100 + i * 64 + 24, &at.to_le_bytes());
            put(&mut b, 0x100 + i * 64 + 32, &len.to_le_bytes());
        }
        put(&mut b, 0x300, names);
        put(&mut b, 0x400, &info("go1.26.4"));
        b
    }

    fn macho() -> Vec<u8> {
        let mut b = b"\xcf\xfa\xed\xfe".to_vec();
        put(&mut b, 16, &1u32.to_le_bytes());
        put(&mut b, 20, &152u32.to_le_bytes());
        put(&mut b, 32, &0x19u32.to_le_bytes());
        put(&mut b, 36, &152u32.to_le_bytes());
        put(&mut b, 32 + 64, &1u32.to_le_bytes());
        put(&mut b, 32 + 72, b"__go_buildinfo\0\0");
        put(&mut b, 32 + 72 + 40, &64u64.to_le_bytes());
        put(&mut b, 32 + 72 + 48, &0x200u32.to_le_bytes());
        put(&mut b, 0x200, &info("go1.25.1"));
        b
    }

    fn pe() -> Vec<u8> {
        let mut b = b"MZ".to_vec();
        put(&mut b, 0x3c, &0x80u32.to_le_bytes());
        put(&mut b, 0x80, b"PE\0\0");
        put(&mut b, 0x86, &2u16.to_le_bytes());
        put(&mut b, 0x94, &0xf0u16.to_le_bytes());
        let table = 0x80 + 24 + 0xf0;
        for (i, (size, at, flags)) in [(64u32, 0x300u32, 0x6000_0020u32), (64, 0x400, 0xc000_0040)].iter().enumerate() {
            put(&mut b, table + i * 40 + 16, &size.to_le_bytes());
            put(&mut b, table + i * 40 + 20, &at.to_le_bytes());
            put(&mut b, table + i * 40 + 36, &flags.to_le_bytes());
        }
        put(&mut b, 0x400, &info("go1.24.9"));
        b
    }

    #[test]
    fn go_binaries_of_every_format() {
        let version = |b: Vec<u8>| go_buildinfo(&mut Cursor::new(b)).unwrap();
        assert_eq!(version(elf()).as_deref(), Some("1.26.4"));
        assert_eq!(version(macho()).as_deref(), Some("1.25.1"));
        assert_eq!(version(pe()).as_deref(), Some("1.24.9"));
        assert_eq!(version(b"#!/bin/sh\n".to_vec()), None);
        // cut files end the search, they do not panic
        for whole in [elf(), macho(), pe()] {
            for n in 0..whole.len() {
                let _ = go_buildinfo(&mut Cursor::new(&whole[..n]));
            }
        }
        // a header that claims gigabytes of sections
        struct Zeros(Vec<u8>, u64, u64);
        impl Read for Zeros {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                for (i, b) in buf.iter_mut().enumerate() {
                    *b = self.0.get(self.1 as usize + i).copied().unwrap_or(0);
                }
                self.1 += buf.len() as u64;
                self.2 += buf.len() as u64;
                Ok(buf.len())
            }
        }
        impl Seek for Zeros {
            fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
                if let SeekFrom::Start(n) = to {
                    self.1 = n;
                }
                Ok(self.1)
            }
        }
        let mut huge = elf();
        put(&mut huge, 58, &u16::MAX.to_le_bytes());
        put(&mut huge, 60, &u16::MAX.to_le_bytes());
        let mut huge = Zeros(huge, 0, 0);
        assert_eq!(go_buildinfo(&mut huge).unwrap(), None);
        assert!(huge.2 < 8 << 20, "read {} bytes", huge.2);
        // this test binary is not a Go program
        let me = std::env::current_exe().unwrap();
        assert_eq!(go_buildinfo(&mut File::open(me).unwrap()).unwrap(), None);
    }

    #[test]
    fn inspector_addresses() {
        let at = |a: &str| inspect_address(&["node".into(), a.into(), "app.js".into()]);
        assert_eq!(at("--inspect").as_deref(), Some("127.0.0.1:9229"));
        assert_eq!(at("--inspect=9300").as_deref(), Some("127.0.0.1:9300"));
        assert_eq!(at("--inspect-brk=0.0.0.0:9301").as_deref(), Some("127.0.0.1:9301"));
        assert_eq!(at("--inspect=10.0.0.5:9302").as_deref(), Some("10.0.0.5:9302"));
        assert_eq!(at("--inspect=0"), None);
        assert_eq!(at("--max-old-space-size=100"), None);
    }

    #[test]
    fn a_long_list_keeps_one_of_every_program() {
        let r = |pid: u32, exe: &str| json!({"runtime": "python", "process.pid": pid, "exe": exe});
        let mut found: Vec<Value> = (0..5000).map(|i| r(i, "/usr/bin/python3")).collect();
        found.push(r(9000, "/opt/venv/bin/python3"));
        assert_eq!(limit(found[..3].to_vec(), MAX_LIST), found[..3]);
        let cut = limit(found, MAX_LIST);
        assert!((500..5000).contains(&cut.len()), "{}", cut.len());
        assert_eq!(cut[1]["process.pid"], 9000);
        assert!(Value::Array(cut).to_string().len() <= MAX_LIST + 1);
    }

    #[test]
    fn a_pool_is_one_entry() {
        let p = |pid, parent, exe: &str| Proc { pid, parent, exe: Some(exe.into()), ..Proc::default() };
        let v = Detector::default().detect(
            &[
                p(4_000_000_001, None, "/usr/sbin/php-fpm8.4"),
                p(4_000_000_002, Some(4_000_000_001), "/usr/sbin/php-fpm8.4"),
                p(4_000_000_003, None, "/usr/bin/python3.13"),
                p(4_000_000_004, None, "/bin/sh"),
            ],
            Path::new("/nonexistent"),
        );
        let seen: Vec<_> = v.iter().map(|r| (r["runtime"].as_str().unwrap(), r["version"].as_str())).collect();
        assert_eq!(seen, [("php", Some("8.4")), ("python", Some("3.13"))]);
        assert_eq!(v[1]["methods"], json!(["prometheus", "py-spy"]));
    }
}
