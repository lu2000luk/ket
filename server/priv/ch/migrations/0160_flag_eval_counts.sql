-- 05 §2.4, §7.2: per-minute flag evaluation counts from the SDKs' `$flag_eval_summary` events (#71); the lifecycle
-- job reads them for "no evaluations" (inactive) and "one variant served" (launched).
-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (per-minute counts per flag, variant and source; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.flag_eval_counts {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), flag_key LowCardinality(String), variant LowCardinality(String),
  source LowCardinality(String), evals UInt64
)
ENGINE = {engine}SummingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, flag_key, ts, variant, source)
TTL toDateTime(ts) + INTERVAL 400 DAY
SETTINGS non_replicated_deduplication_window = 1000;
