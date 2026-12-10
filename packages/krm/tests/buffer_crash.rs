//! The offline buffer survives a killed process (26 §8.4, §20): a child writes batches as fast as it can and is
//! killed mid-stream (SIGKILL / TerminateProcess); reopening truncates any torn record, keeps every complete one in
//! seq order, and appending continues after the last seq.

use std::io::{BufRead, BufReader};
use std::process::{Command, Stdio};

use krm::buffer::Buffer;
use krm::config::server::BufferConfig;

const CHILD_DIR: &str = "KRM_BUFFER_CRASH_DIR";

/// Batches of ~16 KiB that zstd cannot shrink, so a kill can land inside a record.
fn payload(seq: u64) -> Vec<u8> {
    let mut x = seq.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1;
    (0..16_384)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            x as u8
        })
        .collect()
}

fn limits() -> BufferConfig {
    BufferConfig { segment_bytes: 256 << 10, max_bytes: 1 << 30, ..Default::default() }
}

/// The child: appends forever and prints each seq once it is written. Does nothing in a normal test run.
#[test]
fn child_writer() {
    let Ok(dir) = std::env::var(CHILD_DIR) else { return };
    let (mut b, _) = Buffer::open(std::path::Path::new(&dir), limits()).unwrap();
    // the parent kills the child long before this ends
    for seq in 1..u64::MAX {
        b.push(seq, seq as i64, 1, &payload(seq)).unwrap();
        println!("{seq}");
    }
}

#[test]
fn killed_mid_write_recovers_in_order() {
    let dir = std::env::temp_dir().join(format!("krm-crash-{}", krm::proto::random_u64()));
    let mut child = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "child_writer", "--nocapture", "--test-threads=1"])
        .env(CHILD_DIR, &dir)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut seen = 0u64;
    for line in BufReader::new(child.stdout.take().unwrap()).lines() {
        if let Ok(n) = line.unwrap_or_default().trim().parse::<u64>() {
            seen = n;
            if n >= 150 {
                break;
            }
        }
    }
    child.kill().unwrap();
    child.wait().unwrap();
    assert!(seen >= 150, "the child wrote batches");

    let (mut b, rec) = Buffer::open(&dir, limits()).unwrap();
    assert!(rec.records as u64 >= seen, "every printed batch survived: {rec:?} after {seen}");
    let last = b.last_seq();
    assert_eq!(last, rec.records as u64, "records are 1..=last with no hole");
    b.push(last + 1, 0, 1, &payload(last + 1)).unwrap();
    let mut want = 1;
    while let Some(r) = b.front().unwrap() {
        assert_eq!(r.seq, want);
        assert_eq!(r.batch, payload(r.seq), "seq {} intact", r.seq);
        b.ack_front().unwrap();
        want += 1;
    }
    assert_eq!(want, last + 2);
    std::fs::remove_dir_all(&dir).unwrap();
}
