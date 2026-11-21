-- 06 §2.3, §2.12: until the crash pipeline (#87) groups and symbolicates, the edge's crash_raw WAL records are
-- written to crash_occurrences ungrouped (zero issue_id and fingerprint). payload is the normalized event JSON (the
-- 06 §2.12 column), identity_verified the 01 §4.7 mark. Both fall under the table's DSR row deletion.
ALTER TABLE {database}.crash_occurrences {on_cluster} ADD COLUMN IF NOT EXISTS payload String CODEC(ZSTD(3));

ALTER TABLE {database}.crash_occurrences {on_cluster} ADD COLUMN IF NOT EXISTS identity_verified UInt8;
