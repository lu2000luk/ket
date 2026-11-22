-- 06 §5.3.2 (#92): the consent proof ledger. One row per `$consent` item the edge kept (`Ket.Compliance.Consent`):
-- who (ids as sent), when, the enforced bitmask, the recorded purpose states, policy and banner versions, source,
-- GPC / TCF, and the region and mode the edge applied. Kept 5 years (06 §5.5.1); on erasure the identifiers are
-- pseudonymized, not deleted, while the env keeps consent proof (OD-22). The TTL counts from `received_at` (server
-- time), so a client-sent `ts` far in the past cannot get its proof purged at the next merge.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id,anonymous_id,app_user_id mode=pseudonymize
CREATE TABLE IF NOT EXISTS {database}.consent_records {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,
  user_id UUID, distinct_id String, anonymous_id String, app_user_id String, session_id UUID,
  consent UInt16, purposes String, policy_version String, banner_version String,
  source LowCardinality(String), gpc UInt8, tcf String CODEC(ZSTD(3)),
  region LowCardinality(String), mode LowCardinality(String),
  received_at DateTime64(3, 'UTC'), retention_days UInt16,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_distinct distinct_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, ts, uuid)
TTL toDateTime(received_at) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;
