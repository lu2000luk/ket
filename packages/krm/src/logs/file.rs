//! Tailing files (26 §7.4). Files are looked at every `poll_interval`: polling sees changes on network and overlay
//! filesystems, where change notifications do not arrive, and one mechanism covers every platform.
//!
//! A file is known by its identity (device and inode, or Windows' volume and file index) and by a hash of its first
//! bytes:
//!
//! - **Rename rotation.** The open handle follows the renamed file; it is read until nothing came for `rotate_wait`.
//!   The new file of the old name has another identity and is read from its beginning.
//! - **Copytruncate.** The file is shorter than what was read, or its first bytes changed: it is read from the
//!   beginning again. The copy, when a glob matches it, has the first bytes of the file it was made from, so it
//!   continues where that one was.
//! - **Restart.** Saved positions are found by identity, or by path and first bytes; a file that was renamed while KRM
//!   was down is looked for in its directory.

use std::collections::HashMap;
use std::fs::File;
use std::hash::Hasher;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use opentelemetry_proto::tonic::logs::v1::LogRecord;
use regex::Regex;
use serde::{Deserialize, Serialize};

use super::parse::{Parser, attr, text};
use crate::config::custom::{LogFile, LogStart};

const HEAD_BYTES: usize = 256;
const BLOCK: usize = 64 * 1024;
/// Bytes and records of one poll at most, so a large backlog is sent in pieces.
const POLL_BYTES: usize = 256 * 1024;
const POLL_RECORDS: usize = 1000;
/// Open files per source.
const MAX_FILES: usize = 1000;
const MAX_RECORD: usize = 256 * 1024;
const COMPRESSED: &[&str] = &["gz", "zst", "bz2", "xz", "lz4", "lzma", "br", "zip", "7z"];

/// Hash of the first `len` bytes (at most 256).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Head {
    len: usize,
    hash: u64,
}

impl Head {
    fn read(f: &mut File, max: usize) -> io::Result<Self> {
        let mut buf = Vec::with_capacity(max);
        f.seek(SeekFrom::Start(0))?;
        f.take(max as u64).read_to_end(&mut buf)?;
        let mut h = siphasher::sip::SipHasher13::new();
        h.write(&buf);
        Ok(Self { len: buf.len(), hash: h.finish() })
    }

    /// Whether `f` still (or also) starts with these bytes; every file starts with none.
    fn matches(&self, f: &mut File) -> bool {
        self.len == 0 || Head::read(f, self.len).is_ok_and(|h| h == *self)
    }
}

/// A saved position: everything before `offset` was handed over.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct Saved {
    path: PathBuf,
    id: String,
    head: Head,
    offset: u64,
}

#[derive(Debug)]
struct Group {
    text: String,
    lines: u32,
    cut: bool,
    end: u64,
    last: Instant,
}

#[derive(Debug)]
struct Tracked {
    path: PathBuf,
    id: String,
    file: File,
    head: Head,
    /// What a truncated file was before, to recognize its copy.
    before: Option<(Head, u64)>,
    size: u64,
    /// Bytes read from the file so far; `buf` holds the last ones, not split into lines yet.
    offset: u64,
    buf: Vec<u8>,
    /// Inside a line that was cut already.
    skipping: bool,
    group: Option<Group>,
    /// Everything before this was emitted or filtered.
    done: u64,
    listed: bool,
    active: Instant,
}

impl Tracked {
    fn saved(&self) -> Saved {
        Saved { path: self.path.clone(), id: self.id.clone(), head: self.head, offset: self.done }
    }

    fn rewind(&mut self, to: u64) {
        self.offset = to;
        self.done = to;
        self.buf.clear();
        self.skipping = false;
        self.group = None;
    }
}

#[derive(Debug, Default)]
pub struct Poll {
    pub records: Vec<LogRecord>,
    pub bytes: u64,
    pub filtered: u64,
    /// Bytes not read yet.
    pub lag: u64,
    /// More can be read right away.
    pub more: bool,
    /// The positions after these records, when they changed.
    pub positions: Option<serde_json::Value>,
    pub error: Option<String>,
}

pub struct FileSource {
    cfg: LogFile,
    rotate_wait: Duration,
    parser: Parser,
    start_pattern: Option<Regex>,
    files: Vec<Tracked>,
    /// Copies still being written, by identity, since when.
    copies: HashMap<String, Instant>,
    saved: Vec<Saved>,
    /// Files present at the first look obey `start`; later ones are new.
    first: bool,
    tokens: f64,
    filled: Instant,
    last_positions: Vec<Saved>,
    turn: usize,
}

impl FileSource {
    pub fn new(
        cfg: LogFile,
        rotate_wait: Duration,
        saved: Option<serde_json::Value>,
        now: Instant,
    ) -> Result<Self, String> {
        let saved: Option<Vec<Saved>> = saved.and_then(|v| serde_json::from_value(v).ok());
        Ok(Self {
            parser: Parser::new(&cfg)?,
            start_pattern: match &cfg.multiline {
                Some(m) => Some(Regex::new(&m.start_pattern).map_err(|e| format!("multiline.start_pattern: {e}"))?),
                None => None,
            },
            // a source with saved positions was here before: what is new now appeared while KRM was down
            first: saved.is_none(),
            saved: saved.unwrap_or_default(),
            tokens: f64::from(cfg.rate_limit.unwrap_or(1000)),
            filled: now,
            files: Vec::new(),
            copies: HashMap::new(),
            last_positions: Vec::new(),
            turn: 0,
            rotate_wait,
            cfg,
        })
    }

    /// Reads what is new. `nanos` is the wall-clock time for the records.
    pub fn poll(&mut self, now: Instant, nanos: u64) -> Poll {
        let mut p = Poll::default();
        let rate = f64::from(self.cfg.rate_limit.unwrap_or(1000));
        self.tokens = (self.tokens + now.duration_since(self.filled).as_secs_f64() * rate).min(rate.max(1.0));
        self.filled = now;
        self.scan(now, &mut p);

        let mut files = std::mem::take(&mut self.files);
        // the first file does not use up the rate every time
        self.turn = self.turn.wrapping_add(1);
        let n = files.len();
        for i in 0..n {
            let f = &mut files[(i + self.turn) % n];
            if let Err(e) = self.read(f, now, nanos, &mut p) {
                p.error = Some(format!("{}: {e}", f.path.display()));
            }
            p.lag += f.size.saturating_sub(f.offset) + f.buf.len() as u64;
        }
        files.retain_mut(|f| {
            // a file that left its path is let go once nothing more came for a while
            let over = !f.listed && now.duration_since(f.active) >= self.rotate_wait && f.offset >= f.size;
            if over && !f.buf.contains(&b'\n') {
                if !f.buf.is_empty() && !f.skipping {
                    let line = std::mem::take(&mut f.buf);
                    self.line(f, &line, f.offset, false, now, nanos, &mut p);
                }
                self.end_group(f, nanos, &mut p);
                return false;
            }
            true
        });
        self.files = files;

        let mut positions: Vec<Saved> = self.files.iter().map(Tracked::saved).collect();
        positions.extend(self.saved.iter().cloned());
        if positions != self.last_positions || (positions.is_empty() && self.turn == 1) {
            p.positions = serde_json::to_value(&positions).ok();
            self.last_positions = positions;
        }
        p
    }

    fn scan(&mut self, now: Instant, p: &mut Poll) {
        self.files.iter_mut().for_each(|f| f.listed = false);
        let mut opened: HashMap<String, ()> = HashMap::new();
        for pattern in self.cfg.paths.clone() {
            let Ok(paths) = glob::glob(&pattern) else { continue };
            for path in paths {
                let path = match path {
                    Ok(p) => p,
                    Err(e) => {
                        p.error = Some(hint(e.path(), e.error()));
                        continue;
                    }
                };
                let compressed = path.extension().is_some_and(|e| COMPRESSED.iter().any(|c| e.eq_ignore_ascii_case(c)));
                if compressed || !path.is_file() {
                    continue;
                }
                match identify(&path) {
                    Ok(id) if opened.contains_key(&id) => {}
                    Ok(id) => {
                        opened.insert(id.clone(), ());
                        if let Some(f) = self.files.iter_mut().find(|f| f.id == id) {
                            f.listed = true;
                        } else if self.files.len() >= MAX_FILES {
                            p.error = Some(format!("more than {MAX_FILES} files match; narrow the paths"));
                        } else if let Err(e) = self.open(path.clone(), id, true, now) {
                            p.error = Some(hint(&path, &e));
                        }
                    }
                    Err(e) => p.error = Some(hint(&path, &e)),
                }
            }
        }
        self.first = false;
        self.copies.retain(|id, _| opened.contains_key(id));
        let mut kept = Vec::new();
        // saved files that are not where they were: renamed while KRM was down
        for s in std::mem::take(&mut self.saved) {
            let Some(dir) = s.path.parent().and_then(|d| std::fs::read_dir(d).ok()) else {
                // a volume that is not mounted yet keeps its positions
                kept.push(s);
                continue;
            };
            let renamed = dir.flatten().map(|e| e.path()).find(|p| {
                p.is_file()
                    && identify(p).is_ok_and(|id| id == s.id)
                    && File::open(p).is_ok_and(|mut f| s.head.matches(&mut f))
            });
            if let Some(path) = renamed
                && !self.files.iter().any(|f| f.id == s.id)
            {
                let id = s.id.clone();
                self.saved.push(s);
                let _ = self.open(path, id, false, now);
                self.saved.clear();
            }
        }
        self.saved = kept;
    }

    fn open(&mut self, path: PathBuf, id: String, listed: bool, now: Instant) -> io::Result<()> {
        let mut file = File::open(&path)?;
        let size = file.metadata()?.len();
        let head = Head::read(&mut file, HEAD_BYTES)?;
        let known = self.saved.iter().position(|s| (s.id == id || s.path == path) && s.head.matches(&mut file));
        let (mut name, mut offset) = (path.clone(), 0);
        match known.map(|i| self.saved.swap_remove(i)) {
            Some(s) if s.offset <= size => {
                (name, offset) = (s.path, s.offset);
            }
            Some(_) => {}
            None if self.first && self.cfg.start == LogStart::End => offset = size,
            None if self.first => {}
            // the copy copytruncate is about to write, or a new file: the content tells
            None if size == 0 => return Ok(()),
            None => {
                // the copy copytruncate made of a file that was read already
                let of = |h: &Head, at: u64, file: &mut File| h.len > 0 && at > 0 && h.matches(file);
                let copied = self.files.iter().find_map(|f| match &f.before {
                    Some((h, at)) if of(h, *at, &mut file) => Some(*at),
                    _ if of(&f.head, f.done, &mut file) => Some(f.done),
                    _ => None,
                });
                // still being written: the part that was read must be there first. A file that stays shorter is another
                // one with the same beginning
                if copied.is_some_and(|at| at > size)
                    && now.duration_since(*self.copies.entry(id.clone()).or_insert(now)) < self.rotate_wait
                {
                    return Ok(());
                }
                self.copies.remove(&id);
                offset = copied.filter(|at| *at <= size).unwrap_or(0);
            }
        }
        self.files.push(Tracked {
            path: name,
            id,
            file,
            head,
            before: None,
            size,
            offset,
            buf: Vec::new(),
            skipping: false,
            group: None,
            done: offset,
            listed,
            active: now,
        });
        Ok(())
    }

    fn read(&mut self, f: &mut Tracked, now: Instant, nanos: u64, p: &mut Poll) -> io::Result<()> {
        f.size = f.file.metadata()?.len();
        if f.size < f.offset || !f.head.matches(&mut f.file) {
            self.end_group(f, nanos, p);
            f.before = Some((f.head, f.done));
            f.rewind(0);
            f.head = Head::default();
        }
        if f.head.len < HEAD_BYTES && f.size > f.head.len as u64 {
            f.head = Head::read(&mut f.file, HEAD_BYTES)?;
        }
        loop {
            self.lines(f, now, nanos, p);
            let full = self.tokens < 1.0 || p.bytes as usize >= POLL_BYTES || p.records.len() >= POLL_RECORDS;
            if full {
                p.more |= f.offset < f.size || f.buf.contains(&b'\n');
                return Ok(());
            }
            let mut block = vec![0; BLOCK];
            f.file.seek(SeekFrom::Start(f.offset))?;
            let n = f.file.read(&mut block)?;
            if n == 0 {
                break;
            }
            f.offset += n as u64;
            f.size = f.size.max(f.offset);
            p.bytes += n as u64;
            f.active = now;
            f.buf.extend_from_slice(&block[..n]);
        }
        let wait = self.cfg.multiline.as_ref().and_then(|m| m.timeout).map_or(Duration::from_secs(2), |d| d.duration());
        if f.group.as_ref().is_some_and(|g| now.duration_since(g.last) >= wait) {
            self.end_group(f, nanos, p);
        }
        Ok(())
    }

    /// Takes the complete lines out of the buffer, as far as the rate allows.
    fn lines(&mut self, f: &mut Tracked, now: Instant, nanos: u64, p: &mut Poll) {
        let max = self.cfg.max_line_bytes.unwrap_or(16 << 10) as usize;
        let buf = std::mem::take(&mut f.buf);
        let base = f.offset - buf.len() as u64;
        let mut at = 0;
        while self.tokens >= 1.0 && p.records.len() < POLL_RECORDS {
            let Some(n) = buf[at..].iter().position(|b| *b == b'\n') else { break };
            let line = &buf[at..at + n];
            at += n + 1;
            if std::mem::take(&mut f.skipping) {
                if f.group.is_none() {
                    f.done = base + at as u64;
                }
                continue;
            }
            self.tokens -= 1.0;
            let (line, cut) = if line.len() > max { (&line[..max], true) } else { (line, false) };
            self.line(f, line, base + at as u64, cut, now, nanos, p);
        }
        let rest = &buf[at..];
        if f.skipping && !rest.contains(&b'\n') {
            if f.group.is_none() {
                f.done = f.offset;
            }
            return;
        }
        if rest.len() > max && !rest.contains(&b'\n') {
            // a line without an end in sight is not kept in memory
            self.line(f, &rest[..max], f.offset, true, now, nanos, p);
            f.skipping = true;
            return;
        }
        f.buf = rest.to_vec();
    }

    /// One line that ends at `end` in the file.
    #[expect(clippy::too_many_arguments)]
    fn line(&self, f: &mut Tracked, line: &[u8], end: u64, cut: bool, now: Instant, nanos: u64, p: &mut Poll) {
        let line = String::from_utf8_lossy(line.strip_suffix(b"\r").unwrap_or(line)).into_owned();
        let (Some(start), Some(m)) = (&self.start_pattern, &self.cfg.multiline) else {
            self.emit(f, &line, cut, nanos, p);
            f.done = end;
            return;
        };
        let max_lines = m.max_lines.unwrap_or(500);
        let joins = f.group.as_ref().is_some_and(|g| g.lines < max_lines && g.text.len() + line.len() < MAX_RECORD);
        if !joins || start.is_match(&line) {
            self.end_group(f, nanos, p);
            f.group = Some(Group { text: line, lines: 1, cut, end, last: now });
        } else if let Some(g) = &mut f.group {
            g.text.push('\n');
            g.text.push_str(&line);
            g.lines += 1;
            g.cut |= cut;
            g.end = end;
            g.last = now;
        }
    }

    fn end_group(&self, f: &mut Tracked, nanos: u64, p: &mut Poll) {
        if let Some(g) = f.group.take() {
            self.emit(f, &g.text, g.cut, nanos, p);
            f.done = g.end;
        }
    }

    fn emit(&self, f: &Tracked, line: &str, cut: bool, nanos: u64, p: &mut Poll) {
        if line.trim().is_empty() {
            return;
        }
        if !self.parser.keeps(line) {
            p.filtered += 1;
            return;
        }
        let mut r = self.parser.record(line, nanos);
        r.attributes.push(attr("log.file.path", text(f.path.to_string_lossy())));
        r.attributes.push(attr("log.file.name", text(f.path.file_name().unwrap_or_default().to_string_lossy())));
        if cut {
            r.attributes.push(attr(
                "krm.log.truncated",
                opentelemetry_proto::tonic::common::v1::any_value::Value::BoolValue(true),
            ));
        }
        p.records.push(r);
    }
}

fn hint(path: &Path, e: &io::Error) -> String {
    let fix = match e.kind() {
        io::ErrorKind::PermissionDenied if cfg!(target_os = "linux") => {
            "; let KRM's user read it, for example with `krm service install --group adm`"
        }
        io::ErrorKind::PermissionDenied => "; let KRM's user read it",
        _ => "",
    };
    format!("{}: {e}{fix}", path.display())
}

#[cfg(unix)]
fn identify(path: &Path) -> io::Result<String> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(path)?;
    Ok(format!("{}:{}", m.dev(), m.ino()))
}

#[cfg(windows)]
fn identify(path: &Path) -> io::Result<String> {
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::HANDLE;
    use windows::Win32::Storage::FileSystem::{BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle};
    let f = File::open(path)?;
    let mut i = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: the handle is open for the call and `i` is a valid out-pointer
    unsafe { GetFileInformationByHandle(HANDLE(f.as_raw_handle()), &mut i) }?;
    Ok(format!("{}:{}", i.dwVolumeSerialNumber, (u64::from(i.nFileIndexHigh) << 32) | u64::from(i.nFileIndexLow)))
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;
    use opentelemetry_proto::tonic::common::v1::any_value::Value as V;
    use serde_json::{Value, json};

    struct Dir(PathBuf);

    impl Dir {
        fn new() -> Self {
            let d = std::env::temp_dir().join(format!("krm-tail-{:x}", crate::proto::random_u64()));
            std::fs::create_dir_all(&d).unwrap();
            Self(d)
        }
        fn path(&self, n: &str) -> PathBuf {
            self.0.join(n)
        }
        fn append(&self, n: &str, s: &str) {
            let mut f = std::fs::OpenOptions::new().append(true).create(true).open(self.path(n)).unwrap();
            f.write_all(s.as_bytes()).unwrap();
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct Tail {
        source: FileSource,
        now: Instant,
        positions: Option<Value>,
    }

    impl Tail {
        fn new(d: &Dir, extra: Value, saved: Option<Value>) -> Self {
            let mut o = json!({"name": "t", "paths": [d.path("app.log*").to_string_lossy()], "start": "beginning"});
            o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
            let now = Instant::now();
            let source =
                FileSource::new(serde_json::from_value(o).unwrap(), Duration::from_secs(30), saved, now).unwrap();
            Self { source, now, positions: None }
        }
        /// The bodies of a poll `ms` later.
        fn after(&mut self, ms: u64) -> Vec<String> {
            self.now += Duration::from_millis(ms);
            let p = self.source.poll(self.now, 1);
            assert_eq!(p.error, None);
            if p.positions.is_some() {
                self.positions = p.positions;
            }
            p.records
                .iter()
                .map(|r| match r.body.as_ref().unwrap().value.as_ref().unwrap() {
                    V::StringValue(s) => s.clone(),
                    v => panic!("{v:?}"),
                })
                .collect()
        }
    }

    #[test]
    fn follows_new_lines_and_waits_for_the_line_end() {
        let d = Dir::new();
        d.append("app.log", "one\r\ntw");
        let mut t = Tail::new(&d, json!({}), None);
        assert_eq!(t.after(0), ["one"]);
        d.append("app.log", "o\n\nthree\n");
        assert_eq!(t.after(1000), ["two", "three"]);
        assert!(t.after(1000).is_empty());
    }

    #[test]
    fn start_end_skips_old_lines_but_new_files_are_read_whole() {
        let d = Dir::new();
        d.append("app.log", "old\n");
        let mut t = Tail::new(&d, json!({"start": "end"}), None);
        assert!(t.after(0).is_empty());
        d.append("app.log", "new\n");
        d.append("app.log.other", "first\n");
        let mut got = t.after(1000);
        got.sort();
        assert_eq!(got, ["first", "new"]);
    }

    #[test]
    fn rename_rotation() {
        let d = Dir::new();
        d.append("app.log", "1\n");
        let mut t = Tail::new(&d, json!({"paths": [d.path("app.log").to_string_lossy()]}), None);
        assert_eq!(t.after(0), ["1"]);
        // the writer still has the old file open after the rename
        let mut old = std::fs::OpenOptions::new().append(true).open(d.path("app.log")).unwrap();
        std::fs::rename(d.path("app.log"), d.path("app.log.1")).unwrap();
        old.write_all(b"2 late\n").unwrap();
        d.append("app.log", "3 new\n");
        let mut got = t.after(1000);
        got.sort();
        assert_eq!(got, ["2 late", "3 new"]);
        old.write_all(b"4 later").unwrap();
        assert!(t.after(1000).is_empty());
        assert_eq!(t.source.files.len(), 2);
        // let go after rotate_wait, with the line that never got its end
        assert_eq!(t.after(31_000), ["4 later"]);
        assert_eq!(t.source.files.len(), 1);
    }

    #[test]
    fn a_renamed_file_the_glob_still_matches_is_not_read_twice() {
        let d = Dir::new();
        d.append("app.log", "1\n2\n");
        let mut t = Tail::new(&d, json!({}), None);
        assert_eq!(t.after(0), ["1", "2"]);
        std::fs::rename(d.path("app.log"), d.path("app.log.1")).unwrap();
        d.append("app.log", "3\n");
        assert_eq!(t.after(1000), ["3"]);
        d.append("app.log.1.gz", "\u{1f}not text\n");
        assert!(t.after(1000).is_empty());
    }

    #[test]
    fn copytruncate_rotation() {
        let d = Dir::new();
        d.append("app.log", "1 long enough\n2\n");
        let mut t = Tail::new(&d, json!({}), None);
        assert_eq!(t.after(0), ["1 long enough", "2"]);
        d.append("app.log", "3 before the copy\n");
        std::fs::copy(d.path("app.log"), d.path("app.log.1")).unwrap();
        std::fs::OpenOptions::new().write(true).open(d.path("app.log")).unwrap().set_len(0).unwrap();
        d.append("app.log", "4\n");
        let mut got = t.after(1000);
        got.sort();
        assert_eq!(got, ["3 before the copy", "4"], "the unread end comes from the copy, nothing comes twice");
        // truncated and already longer than what was read
        std::fs::OpenOptions::new().write(true).open(d.path("app.log")).unwrap().set_len(0).unwrap();
        d.append("app.log", "5 is longer than the four before it\n");
        assert_eq!(t.after(1000), ["5 is longer than the four before it"]);
    }

    #[test]
    fn a_copy_seen_while_it_is_written() {
        let d = Dir::new();
        let one = "1".repeat(300);
        let old = format!("{one}\n2\n");
        d.append("app.log", &old);
        let mut t = Tail::new(&d, json!({}), None);
        assert_eq!(t.after(0), [&one, "2"]);
        d.append("app.log", "3\n");
        for (part, want) in [("", vec!["3"]), (&old[..301], vec![]), ("2\n3\n", vec![])] {
            d.append("app.log.1", part);
            assert_eq!(t.after(1000), want, "{part:?}");
        }
        // truncated to nothing, looked at twice, then copied late: the copy is still recognized
        std::fs::OpenOptions::new().write(true).open(d.path("app.log")).unwrap().set_len(0).unwrap();
        assert!(t.after(1000).is_empty());
        assert!(t.after(1000).is_empty());
        d.append("app.log.2", &format!("{old}3\n"));
        assert!(t.after(1000).is_empty());
        // another file with the same beginning is read once it is clear that nothing more comes
        d.append("app.log.3", &old);
        assert!(t.after(1000).is_empty());
        assert_eq!(t.after(31_000), [&one, "2"]);
    }

    #[test]
    fn resumes_after_a_restart() {
        let d = Dir::new();
        d.append("app.log", "1\n2\n");
        let mut t = Tail::new(&d, json!({}), None);
        assert_eq!(t.after(0), ["1", "2"]);
        let saved = t.positions.clone();
        drop(t);
        d.append("app.log", "3\n");
        // `start: end` is for the first time only
        let mut t = Tail::new(&d, json!({"start": "end"}), saved.clone());
        assert_eq!(t.after(0), ["3"]);
        drop(t);
        // renamed out of the glob's reach and replaced while KRM was down
        std::fs::rename(d.path("app.log"), d.path("rotated")).unwrap();
        d.append("app.log", "4\n");
        let mut t = Tail::new(&d, json!({"paths": [d.path("app.log").to_string_lossy()]}), saved);
        let mut got = t.after(0);
        got.sort();
        assert_eq!(got, ["3", "4"]);
    }

    #[test]
    fn multiline_records() {
        let d = Dir::new();
        d.append("app.log", "ERR a\n  at x\n  at y\nERR b\n");
        let m = json!({"multiline": {"start_pattern": "^ERR", "max_lines": 3}});
        let mut t = Tail::new(&d, m.clone(), None);
        assert_eq!(t.after(0), ["ERR a\n  at x\n  at y"]);
        // a restart before the record is complete reads it again from its first line
        let saved = t.positions.clone();
        d.append("app.log", "  at z\n");
        let mut again = Tail::new(&d, m, saved);
        assert!(again.after(0).is_empty());
        assert!(t.after(1000).is_empty());
        assert_eq!(t.after(2000), ["ERR b\n  at z"], "nothing followed for the timeout");
        assert_eq!(again.after(2000), ["ERR b\n  at z"]);
        d.append("app.log", "ERR c\n1\n2\n3\n");
        assert_eq!(t.after(1000), ["ERR c\n1\n2"], "max_lines closes a record");
    }

    #[test]
    fn long_lines_rate_and_filters() {
        let d = Dir::new();
        d.append("app.log", &format!("{}\nb\n", "a".repeat(1000)));
        let mut t = Tail::new(&d, json!({"max_line_bytes": 256, "rate_limit": 3, "exclude": ["^skip"]}), None);
        let got = t.after(0);
        assert_eq!((got[0].len(), got[1].as_str()), (256, "b"));
        d.append("app.log", "1\nskip\n2\n3\n4\n5\n");
        // one token was left; three more come per second
        assert_eq!(t.after(0), ["1"]);
        assert_eq!(t.after(1000), ["2", "3"]);
        assert_eq!(t.after(1000), ["4", "5"], "a slow reader is late, it loses nothing");
        // a line longer than the limit without an end does not grow the buffer
        d.append("app.log", &"x".repeat(5000));
        assert_eq!(t.after(1000), ["x".repeat(256)]);
        assert!(t.source.files[0].buf.is_empty());
        d.append("app.log", "xx\nnext\n");
        assert_eq!(t.after(1000), ["next"]);
    }
}
