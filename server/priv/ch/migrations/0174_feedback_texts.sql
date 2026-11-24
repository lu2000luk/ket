-- Feedback text mirror (06 §3.3, #90): search, analytics and AI clustering over the app DB `feedback` rows (the
-- source of truth). One row per feedback version (`version` = the app row's `updated_at` in unix seconds); triage
-- (#91) inserts a later version with the embedding; the newest version wins. Numbered 0174: 0070 predates later files.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback_texts {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), feedback_id UUID,
  user_id UUID, app_user_id String, anonymous_id String,
  kind LowCardinality(String), rating Nullable(Int16), source LowCardinality(String),
  sentiment_value LowCardinality(String), sentiment_score Nullable(Float32),
  message String CODEC(ZSTD(3)),
  embedding_model LowCardinality(String),
  embedding Array(Float32),
  version UInt32,
  retention_days UInt16,
  INDEX idx_msg lower(message) TYPE ngrambf_v1(3, 65536, 3, 0) GRANULARITY 1
)
ENGINE = {engine}ReplacingMergeTree(version)
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, ts, feedback_id)
TTL toDateTime(ts) + toIntervalDay(retention_days);
