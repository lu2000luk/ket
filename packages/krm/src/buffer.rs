//! The disk-backed offline buffer (26 §8.4): append-only segment files in `buffer_dir`, each record an encoded batch
//! (zstd) behind a header with its length, CRC32, `seq`, creation time and point count. Records leave in `seq` order
//! and a segment is deleted once every record in it is acknowledged. At the cap, `drop_oldest` deletes the oldest
//! segment, `drop_newest` refuses the new batch and `block` reports `Full` so the shipper stops taking points. A torn
//! last record (the process died mid-write) fails its CRC and is truncated when the buffer opens; delivery is at
//! least once (a record acknowledged in a segment not yet deleted is resent after a restart; the server dedupes).
//!
//! The buffer has one owner (the shipper task); `krm buffer stats` and `krm buffer clear` open it while the agent is
//! stopped.

use std::collections::VecDeque;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::config::server::{BufferConfig, BufferPolicy};

/// First bytes of every segment file.
const MAGIC: &[u8; 8] = b"KRMBUF1\n";
/// `len u32 | crc u32 | seq u64 | created_ms i64 | points u32`, little endian.
const HEADER: usize = 28;
const SEGMENT_EXT: &str = "seg";
const SEQ_FILE: &str = "seq";
/// Segments are synced at close and at least this often while written.
const SYNC_EVERY: Duration = Duration::from_secs(5);

#[derive(Debug, Clone)]
struct RecordMeta {
    offset: u64,
    len: u32,
    crc: u32,
    seq: u64,
    created_ms: i64,
    points: u32,
}

#[derive(Debug)]
struct Segment {
    id: u64,
    path: PathBuf,
    size: u64,
    /// Records not yet acknowledged, oldest first.
    records: VecDeque<RecordMeta>,
}

/// A buffered batch.
#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    pub seq: u64,
    pub created_ms: i64,
    pub points: u32,
    /// The encoded batch (protobuf, uncompressed).
    pub batch: Vec<u8>,
}

/// What happened to a pushed batch.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Push {
    Stored,
    /// `drop_newest` at the cap: the batch was dropped (and counted).
    Dropped,
    /// `block` at the cap: nothing was written; collection should pause.
    Full,
}

/// What opening the buffer found.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
pub struct Recovery {
    pub segments: usize,
    pub records: usize,
    /// Bytes cut from segment tails that failed their CRC (a torn write).
    pub truncated_bytes: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize)]
pub struct BufferStats {
    pub dir: PathBuf,
    pub bytes: u64,
    pub batches: u64,
    pub segments: usize,
    pub oldest_seq: Option<u64>,
    pub newest_seq: Option<u64>,
    pub oldest_age_s: Option<f64>,
    pub dropped_batches: u64,
    pub dropped_points: u64,
}

#[derive(Debug)]
pub struct Buffer {
    dir: PathBuf,
    limits: BufferConfig,
    segments: VecDeque<Segment>,
    /// The segment being written (always the last of `segments` when set).
    writer: Option<File>,
    next_id: u64,
    bytes: u64,
    dirty: bool,
    last_sync: Instant,
    last_seq: u64,
    pub dropped_batches: u64,
    pub dropped_points: u64,
}

fn crc(seq: u64, created_ms: i64, points: u32, payload: &[u8]) -> u32 {
    let mut h = crc32fast::Hasher::new();
    h.update(&seq.to_le_bytes());
    h.update(&created_ms.to_le_bytes());
    h.update(&points.to_le_bytes());
    h.update(payload);
    h.finalize()
}

fn segment_path(dir: &Path, id: u64) -> PathBuf {
    dir.join(format!("{id:020}.{SEGMENT_EXT}"))
}

/// Default `buffer_dir` for this OS when `krm.toml` sets none.
pub fn default_dir() -> PathBuf {
    if cfg!(windows) {
        let base =
            std::env::var_os("ProgramData").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
        base.join("krm").join("buffer")
    } else if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/krm/buffer")
    } else if cfg!(target_os = "freebsd") {
        PathBuf::from("/var/db/krm/buffer")
    } else {
        PathBuf::from("/var/lib/krm/buffer")
    }
}

/// Reads every intact record of a segment; returns them and the length of the intact prefix.
fn scan(path: &Path) -> io::Result<(Vec<RecordMeta>, u64, u64)> {
    let mut data = Vec::new();
    File::open(path)?.read_to_end(&mut data)?;
    let total = data.len() as u64;
    if data.len() < MAGIC.len() || &data[..MAGIC.len()] != MAGIC {
        return Ok((Vec::new(), 0, total));
    }
    let mut at = MAGIC.len();
    let mut records = Vec::new();
    while data.len() - at >= HEADER {
        let h = &data[at..at + HEADER];
        let len = u32::from_le_bytes(h[0..4].try_into().expect("4 bytes"));
        let sum = u32::from_le_bytes(h[4..8].try_into().expect("4 bytes"));
        let seq = u64::from_le_bytes(h[8..16].try_into().expect("8 bytes"));
        let created_ms = i64::from_le_bytes(h[16..24].try_into().expect("8 bytes"));
        let points = u32::from_le_bytes(h[24..28].try_into().expect("4 bytes"));
        let end = at + HEADER + len as usize;
        if end > data.len() || crc(seq, created_ms, points, &data[at + HEADER..end]) != sum {
            break;
        }
        records.push(RecordMeta { offset: at as u64, len, crc: sum, seq, created_ms, points });
        at = end;
    }
    Ok((records, at as u64, total))
}

impl Buffer {
    /// Opens (or creates) the buffer in `dir`, truncating torn tails. New records go to a new segment.
    pub fn open(dir: &Path, limits: BufferConfig) -> io::Result<(Self, Recovery)> {
        fs::create_dir_all(dir)?;
        let mut ids: Vec<u64> = fs::read_dir(dir)?
            .filter_map(|e| e.ok())
            .filter_map(|e| {
                let p = e.path();
                (p.extension()? == SEGMENT_EXT).then(|| p.file_stem()?.to_str()?.parse().ok()).flatten()
            })
            .collect();
        ids.sort_unstable();
        let mut rec = Recovery::default();
        let mut segments = VecDeque::new();
        let mut bytes = 0;
        let mut last_seq = 0;
        for id in ids {
            let path = segment_path(dir, id);
            let (records, good, total) = scan(&path)?;
            if good < total {
                rec.truncated_bytes += total - good;
                OpenOptions::new().write(true).open(&path)?.set_len(good)?;
            }
            if records.is_empty() {
                fs::remove_file(&path)?;
                continue;
            }
            last_seq = last_seq.max(records.iter().map(|r| r.seq).max().unwrap_or(0));
            rec.records += records.len();
            bytes += good;
            segments.push_back(Segment { id, path, size: good, records: records.into() });
        }
        rec.segments = segments.len();
        let next_id = segments.back().map_or(1, |s| s.id + 1);
        let stored_seq = fs::read_to_string(dir.join(SEQ_FILE)).ok().and_then(|s| s.trim().parse().ok()).unwrap_or(0);
        let b = Self {
            dir: dir.to_path_buf(),
            limits,
            segments,
            writer: None,
            next_id,
            bytes,
            dirty: false,
            last_sync: Instant::now(),
            last_seq: last_seq.max(stored_seq),
            dropped_batches: 0,
            dropped_points: 0,
        };
        Ok((b, rec))
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// New limits; a new segment size applies from the next segment.
    pub fn set_limits(&mut self, limits: BufferConfig) {
        self.limits = limits;
    }

    pub fn policy(&self) -> BufferPolicy {
        self.limits.policy
    }

    pub fn is_empty(&self) -> bool {
        self.segments.iter().all(|s| s.records.is_empty())
    }

    pub fn len(&self) -> usize {
        self.segments.iter().map(|s| s.records.len()).sum()
    }

    pub fn bytes(&self) -> u64 {
        self.bytes
    }

    /// The highest seq the agent handed out (buffered or recorded with [`Buffer::note_seq`]).
    pub fn last_seq(&self) -> u64 {
        self.last_seq
    }

    /// Records the last seq handed out so seqs continue after a restart with an empty buffer.
    pub fn note_seq(&mut self, seq: u64) -> io::Result<()> {
        if seq < self.last_seq {
            return Ok(());
        }
        self.last_seq = seq;
        // write + rename: a crash never leaves an empty seq file
        let tmp = self.dir.join(format!("{SEQ_FILE}.tmp"));
        fs::write(&tmp, seq.to_string())?;
        fs::rename(tmp, self.dir.join(SEQ_FILE))
    }

    pub fn oldest_created_ms(&self) -> Option<i64> {
        self.segments.iter().find_map(|s| s.records.front()).map(|r| r.created_ms)
    }

    pub fn stats(&self, now_ms: i64) -> BufferStats {
        let first = self.segments.iter().find_map(|s| s.records.front());
        let last = self.segments.iter().rev().find_map(|s| s.records.back());
        BufferStats {
            dir: self.dir.clone(),
            bytes: self.bytes,
            batches: self.len() as u64,
            segments: self.segments.len(),
            oldest_seq: first.map(|r| r.seq),
            newest_seq: last.map(|r| r.seq),
            oldest_age_s: first.map(|r| (now_ms - r.created_ms).max(0) as f64 / 1000.0),
            dropped_batches: self.dropped_batches,
            dropped_points: self.dropped_points,
        }
    }

    /// Appends an encoded batch, applying the cap and its policy first.
    pub fn push(&mut self, seq: u64, created_ms: i64, points: u32, batch: &[u8]) -> io::Result<Push> {
        let payload = zstd::bulk::compress(batch, 3)?;
        let need = (HEADER + payload.len()) as u64;
        if need + MAGIC.len() as u64 > self.limits.max_bytes {
            // larger than the whole buffer: it can never fit
            self.count_drop(1, points);
            return Ok(Push::Dropped);
        }
        while self.bytes + need + MAGIC.len() as u64 > self.limits.max_bytes {
            match self.limits.policy {
                BufferPolicy::DropNewest => {
                    self.count_drop(1, points);
                    return Ok(Push::Dropped);
                }
                BufferPolicy::Block => return Ok(Push::Full),
                BufferPolicy::DropOldest => {
                    if !self.drop_oldest_segment()? {
                        break;
                    }
                }
            }
        }
        let rolling = self.segments.back().is_none_or(|s| {
            self.writer.is_none() || s.size + need > self.limits.segment_bytes.max(need + MAGIC.len() as u64)
        });
        if rolling {
            self.roll()?;
        }
        let seg = self.segments.back_mut().expect("roll made a segment");
        let w = self.writer.as_mut().expect("roll opened a writer");
        let sum = crc(seq, created_ms, points, &payload);
        let mut rec = Vec::with_capacity(HEADER + payload.len());
        rec.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        rec.extend_from_slice(&sum.to_le_bytes());
        rec.extend_from_slice(&seq.to_le_bytes());
        rec.extend_from_slice(&created_ms.to_le_bytes());
        rec.extend_from_slice(&points.to_le_bytes());
        rec.extend_from_slice(&payload);
        if let Err(e) = w.write_all(&rec) {
            // a torn record must not sit in front of later ones: cut it off and start the next push in a new segment
            let _ = w.set_len(seg.size);
            self.writer = None;
            return Err(e);
        }
        seg.records.push_back(RecordMeta {
            offset: seg.size,
            len: payload.len() as u32,
            crc: sum,
            seq,
            created_ms,
            points,
        });
        seg.size += rec.len() as u64;
        self.bytes += rec.len() as u64;
        self.last_seq = self.last_seq.max(seq);
        self.dirty = true;
        if self.last_sync.elapsed() >= SYNC_EVERY {
            self.sync()?;
        }
        Ok(Push::Stored)
    }

    fn count_drop(&mut self, batches: u64, points: u32) {
        self.dropped_batches += batches;
        self.dropped_points += u64::from(points);
    }

    /// Deletes the oldest segment (closing the writer when it is the only one). False when the buffer is empty.
    fn drop_oldest_segment(&mut self) -> io::Result<bool> {
        if self.segments.len() == 1 {
            self.writer = None;
        }
        let Some(seg) = self.segments.pop_front() else { return Ok(false) };
        self.count_drop(seg.records.len() as u64, seg.records.iter().map(|r| r.points).sum());
        self.bytes -= seg.size;
        remove(&seg.path)?;
        Ok(true)
    }

    /// Closes the current segment (synced) and starts a new one.
    fn roll(&mut self) -> io::Result<()> {
        self.sync()?;
        let id = self.next_id;
        self.next_id += 1;
        let path = segment_path(&self.dir, id);
        let mut f = OpenOptions::new().create_new(true).append(true).open(&path)?;
        f.write_all(MAGIC)?;
        self.bytes += MAGIC.len() as u64;
        self.writer = Some(f);
        self.segments.push_back(Segment { id, path, size: MAGIC.len() as u64, records: VecDeque::new() });
        Ok(())
    }

    /// fsyncs the segment being written when it changed.
    pub fn sync(&mut self) -> io::Result<()> {
        if let (true, Some(w)) = (self.dirty, self.writer.as_mut()) {
            w.sync_data()?;
        }
        self.dirty = false;
        self.last_sync = Instant::now();
        Ok(())
    }

    /// The oldest record not yet acknowledged. A record that fails its CRC on read (the disk changed under it) is
    /// dropped and counted, and the next one is returned.
    pub fn front(&mut self) -> io::Result<Option<Record>> {
        loop {
            while self.segments.front().is_some_and(|s| s.records.is_empty() && !self.is_writer(s.id)) {
                self.pop_segment()?;
            }
            let Some(seg) = self.segments.iter().find(|s| !s.records.is_empty()) else { return Ok(None) };
            let meta = seg.records.front().expect("non-empty").clone();
            let mut f = File::open(&seg.path)?;
            f.seek(SeekFrom::Start(meta.offset + HEADER as u64))?;
            let mut payload = vec![0; meta.len as usize];
            let intact =
                f.read_exact(&mut payload).is_ok() && crc(meta.seq, meta.created_ms, meta.points, &payload) == meta.crc;
            if intact && let Ok(batch) = zstd::bulk::decompress(&payload, 64 << 20) {
                return Ok(Some(Record { seq: meta.seq, created_ms: meta.created_ms, points: meta.points, batch }));
            }
            self.count_drop(1, meta.points);
            self.ack_front()?;
        }
    }

    fn is_writer(&self, id: u64) -> bool {
        self.writer.is_some() && self.segments.back().is_some_and(|s| s.id == id)
    }

    fn pop_segment(&mut self) -> io::Result<()> {
        if let Some(seg) = self.segments.pop_front() {
            self.bytes -= seg.size;
            remove(&seg.path)?;
        }
        Ok(())
    }

    /// Acknowledges the oldest record; its segment is deleted once empty (the segment being written is closed first).
    pub fn ack_front(&mut self) -> io::Result<()> {
        let Some(i) = self.segments.iter().position(|s| !s.records.is_empty()) else { return Ok(()) };
        self.segments[i].records.pop_front();
        if self.segments[i].records.is_empty() {
            let id = self.segments[i].id;
            if self.is_writer(id) {
                self.writer = None;
            }
            // segments before i are empty too (records leave in order)
            for _ in 0..=i {
                self.pop_segment()?;
            }
        }
        Ok(())
    }

    /// Deletes every segment (`krm buffer clear`); dropped counts are not changed.
    pub fn clear(&mut self) -> io::Result<()> {
        self.writer = None;
        while !self.segments.is_empty() {
            self.pop_segment()?;
        }
        Ok(())
    }
}

fn remove(p: &Path) -> io::Result<()> {
    match fs::remove_file(p) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limits(max: u64, seg: u64, policy: BufferPolicy) -> BufferConfig {
        BufferConfig { max_bytes: max, segment_bytes: seg, policy, ..Default::default() }
    }

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("krm-buf-{name}-{}", crate::proto::random_u64()));
        let _ = fs::remove_dir_all(&d);
        d
    }

    fn body(seq: u64) -> Vec<u8> {
        // varied bytes so zstd cannot shrink every record to the same few bytes
        (0..200u64).map(|i| ((seq * 31 + i * 7) % 251) as u8).collect()
    }

    fn drain(b: &mut Buffer) -> Vec<u64> {
        let mut seqs = Vec::new();
        while let Some(r) = b.front().unwrap() {
            assert_eq!(r.batch, body(r.seq));
            seqs.push(r.seq);
            b.ack_front().unwrap();
        }
        seqs
    }

    #[test]
    fn ordered_across_segments_and_reopen() {
        let d = tmp("order");
        let (mut b, rec) = Buffer::open(&d, limits(1 << 20, 600, BufferPolicy::DropOldest)).unwrap();
        assert_eq!(rec, Recovery::default());
        for s in 1..=10 {
            assert_eq!(b.push(s, s as i64, 3, &body(s)).unwrap(), Push::Stored);
        }
        assert!(b.stats(0).segments > 1, "small segments roll");
        drop(b);
        let (mut b, rec) = Buffer::open(&d, limits(1 << 20, 600, BufferPolicy::DropOldest)).unwrap();
        assert_eq!(rec.records, 10);
        assert_eq!(b.last_seq(), 10);
        assert_eq!(b.front().unwrap().unwrap().seq, 1);
        b.ack_front().unwrap();
        b.push(11, 11, 3, &body(11)).unwrap();
        assert_eq!(drain(&mut b), (2..=11).collect::<Vec<_>>());
        assert!(b.is_empty());
        assert_eq!(b.bytes(), 0, "every segment deleted once acknowledged");
        assert_eq!(
            fs::read_dir(&d)
                .unwrap()
                .filter(|e| e.as_ref().unwrap().path().extension().is_some_and(|x| x == "seg"))
                .count(),
            0
        );
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn torn_tail_is_truncated() {
        let d = tmp("torn");
        let (mut b, _) = Buffer::open(&d, limits(1 << 20, 1 << 20, BufferPolicy::DropOldest)).unwrap();
        for s in 1..=3 {
            b.push(s, 0, 1, &body(s)).unwrap();
        }
        b.sync().unwrap();
        drop(b);
        let seg = fs::read_dir(&d)
            .unwrap()
            .map(|e| e.unwrap().path())
            .find(|p| p.extension().is_some_and(|x| x == "seg"))
            .unwrap();
        let full = fs::metadata(&seg).unwrap().len();
        // a half-written fourth record
        let mut f = OpenOptions::new().append(true).open(&seg).unwrap();
        f.write_all(&[200, 0, 0, 0, 1, 2, 3, 4, 4, 0, 0, 0]).unwrap();
        drop(f);
        let (mut b, rec) = Buffer::open(&d, limits(1 << 20, 1 << 20, BufferPolicy::DropOldest)).unwrap();
        assert_eq!(rec.records, 3);
        assert_eq!(rec.truncated_bytes, 12);
        assert_eq!(fs::metadata(&seg).unwrap().len(), full);
        // a flipped byte inside the last record: that record goes, the others stay
        drop(b);
        let mut data = fs::read(&seg).unwrap();
        let n = data.len();
        data[n - 3] ^= 0xff;
        fs::write(&seg, &data).unwrap();
        (b, _) = Buffer::open(&d, limits(1 << 20, 1 << 20, BufferPolicy::DropOldest)).unwrap();
        assert_eq!(drain(&mut b), vec![1, 2]);
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn drop_policies_at_the_cap() {
        let rec_size = |b: &mut Buffer| {
            b.push(1, 0, 5, &body(1)).unwrap();
            let s = b.bytes() - MAGIC.len() as u64;
            b.clear().unwrap();
            s
        };
        let d = tmp("cap-probe");
        let (mut probe, _) = Buffer::open(&d, limits(1 << 20, 1 << 20, BufferPolicy::DropOldest)).unwrap();
        let r = rec_size(&mut probe);
        fs::remove_dir_all(&d).unwrap();
        // room for 4 records in 2 segments of 2
        let seg = MAGIC.len() as u64 + 2 * r + r / 2;
        let max = 2 * seg;

        let d = tmp("oldest");
        let (mut b, _) = Buffer::open(&d, limits(max, seg, BufferPolicy::DropOldest)).unwrap();
        for s in 1..=6 {
            assert_eq!(b.push(s, 0, 5, &body(s)).unwrap(), Push::Stored);
        }
        assert!(b.bytes() <= max);
        assert_eq!((b.dropped_batches, b.dropped_points), (2, 10));
        assert_eq!(drain(&mut b), vec![3, 4, 5, 6]);
        fs::remove_dir_all(&d).unwrap();

        let d = tmp("newest");
        let (mut b, _) = Buffer::open(&d, limits(max, seg, BufferPolicy::DropNewest)).unwrap();
        let got: Vec<Push> = (1..=6).map(|s| b.push(s, 0, 5, &body(s)).unwrap()).collect();
        assert_eq!(&got[4..], &[Push::Dropped, Push::Dropped]);
        assert_eq!(drain(&mut b), vec![1, 2, 3, 4]);
        fs::remove_dir_all(&d).unwrap();

        let d = tmp("block");
        let (mut b, _) = Buffer::open(&d, limits(max, seg, BufferPolicy::Block)).unwrap();
        for s in 1..=4 {
            b.push(s, 0, 5, &body(s)).unwrap();
        }
        assert_eq!(b.push(5, 0, 5, &body(5)).unwrap(), Push::Full);
        assert_eq!(b.dropped_batches, 0, "block never drops");
        b.front().unwrap();
        b.ack_front().unwrap();
        b.front().unwrap();
        b.ack_front().unwrap();
        assert_eq!(b.push(5, 0, 5, &body(5)).unwrap(), Push::Stored, "room again after acks");
        assert_eq!(drain(&mut b), vec![3, 4, 5]);
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn failed_write_does_not_corrupt_later_records() {
        let d = tmp("failwrite");
        let (mut b, _) = Buffer::open(&d, limits(1 << 20, 1 << 20, BufferPolicy::DropOldest)).unwrap();
        b.push(1, 0, 1, &body(1)).unwrap();
        // a read-only handle makes the next write fail like a full disk
        let seg = b.segments.back().unwrap().path.clone();
        b.writer = Some(File::open(&seg).unwrap());
        assert!(b.push(2, 0, 1, &body(2)).is_err());
        b.push(3, 0, 1, &body(3)).unwrap();
        assert_eq!(b.dropped_batches, 0);
        assert_eq!(drain(&mut b), vec![1, 3]);
        assert_eq!(b.dropped_batches, 0, "no record lost to a bad offset");
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn seq_survives_an_empty_buffer() {
        let d = tmp("seq");
        let (mut b, _) = Buffer::open(&d, BufferConfig::default()).unwrap();
        b.note_seq(41).unwrap();
        drop(b);
        let (b, _) = Buffer::open(&d, BufferConfig::default()).unwrap();
        assert_eq!(b.last_seq(), 41);
        fs::remove_dir_all(&d).unwrap();
    }
}
