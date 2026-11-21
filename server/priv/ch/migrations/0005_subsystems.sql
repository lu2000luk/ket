-- Base DDL of other subsystems' tables (02 §7.6). The owning plans add columns by later migrations.

-- crash plan owns grouping and symbolication columns
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.crash_occurrences {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,
  issue_id UUID, fingerprint FixedString(16),
  user_id UUID, distinct_id String, session_id UUID, device_id UUID, client_id UUID,
  release LowCardinality(String), platform LowCardinality(String), level LowCardinality(String),
  priority UInt8,
  handled UInt8, exception_type LowCardinality(String), message String CODEC(ZSTD(3)),
  frames String CODEC(ZSTD(6)),
  os LowCardinality(String), os_version LowCardinality(String), device_model LowCardinality(String),
  app_version LowCardinality(String), country_code LowCardinality(String),
  dump_key String, symbolicated UInt8, properties JSON(max_dynamic_paths = 128),
  received_at DateTime64(3, 'UTC'), retention_days UInt16,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, issue_id, toDate(ts), uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,
  user_id UUID, distinct_id String, session_id UUID, client_id UUID,
  source LowCardinality(String),
  survey_id UUID, question_id LowCardinality(String),
  rating Int16, rating_scale UInt8,
  sentiment_value LowCardinality(String), sentiment_score Nullable(Float32),
  text String CODEC(ZSTD(3)), tags Array(LowCardinality(String)),
  ai_conversation_id String, ai_message_id String,
  estimated UInt8, confidence Float32,
  attachment_keys Array(String), properties JSON(max_dynamic_paths = 128),
  received_at DateTime64(3, 'UTC'), retention_days UInt16
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- AI plan owns semantics
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_requests {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,
  conversation_id String, message_id String, user_id UUID, app_user_id String, client_id UUID,
  virtual_key_id UUID, provider LowCardinality(String), provider_connection_id UUID,
  requested_model LowCardinality(String), model_alias LowCardinality(String), resolved_model LowCardinality(String),
  route_reason LowCardinality(String), status LowCardinality(String), http_status UInt16, error_code LowCardinality(String),
  stream UInt8, input_tokens UInt32, output_tokens UInt32, cache_read_tokens UInt32, cache_write_tokens UInt32,
  reasoning_tokens UInt32, cost_micros Int64, latency_ms UInt32, ttft_ms UInt32, upstream_ms UInt32,
  cache Enum8('none'=0,'provider_hit'=1,'exact_hit'=2), prompt_hash FixedString(16), body_key String,
  properties JSON(max_dynamic_paths = 128), received_at DateTime64(3, 'UTC'), retention_days UInt16,
  INDEX idx_conv conversation_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), resolved_model, uuid)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- first/last exposure per (user, flag, variant, day); flags plan owns semantics
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.flag_exposures {on_cluster}
(
  env_id UUID, flag_key LowCardinality(String), day Date, user_id UUID, variant LowCardinality(String),
  flag_id UUID, experiment_id UUID,
  first_ts SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_ts  SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  exposures SimpleAggregateFunction(sum, UInt64),
  distinct_id SimpleAggregateFunction(any, String),
  rule_id SimpleAggregateFunction(any, String),
  flag_version SimpleAggregateFunction(max, UInt32),
  client_id SimpleAggregateFunction(any, UUID),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, flag_key, day, user_id, variant);

-- edge aggregates warnings per (env, code, event) per 10 s before writing
-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregated warnings; samples hold no identifiers)
CREATE TABLE IF NOT EXISTS {database}.ingest_warnings {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), code LowCardinality(String),
  event LowCardinality(String), count UInt32, sample String CODEC(ZSTD(3)), lib LowCardinality(String)
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, code, ts)
TTL toDateTime(ts) + INTERVAL 30 DAY;

-- heatmaps: one row per click point, exploded from $heatmap events at the edge (duplicates are harmless)
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.heatmap_points {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), uuid UUID,
  user_id UUID, session_id UUID,
  host LowCardinality(String), pathname String CODEC(ZSTD(3)),
  viewport_bucket UInt16,
  type Enum8('click' = 1, 'rageclick' = 2),
  x UInt16,
  y UInt32,
  retention_days UInt16
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, host, pathname, viewport_bucket, toDate(ts))
TTL toDateTime(ts) + toIntervalDay(retention_days);
