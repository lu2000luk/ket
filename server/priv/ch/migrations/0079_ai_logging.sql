-- 04 §10.1, §12, §17.2 (#79): the AI request row's own columns, the redacted bodies and the spend rollups.
-- The 0005 base columns keep their names: uuid = request id (air_), provider_connection_id = provider id (prv_),
-- provider = provider slug, resolved_model = upstream model, virtual_key_id = the key when it is a vk,
-- cache_write_tokens = every cache write, body_key = '' | 'ch' (the ai_bodies row exists).
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS key_id UUID;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS key_kind LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS alias_id UUID;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS origin LowCardinality(String) DEFAULT 'app';

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS purpose LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS api_type LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS model_kind LowCardinality(String) DEFAULT 'chat';

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS ingress_format LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS egress_format LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS translated UInt8;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS attempts UInt8;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS abort_action LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS finish_reason LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS ket_overhead_us UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS tokens_cache_write_5m UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS tokens_cache_write_1h UInt32;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS usage_estimated UInt8;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS upstream_cost_micros Nullable(UInt64);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS client LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS trace_id String;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS log_level LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS log_level_source LowCardinality(String);

-- Redacted, zstd-compressed bodies of `full` requests (§12.2): a side over 64 KB compressed lives in Ket.Storage
-- (`*_ref`, the key) and its inline column is empty. Rows with a ref outlive the retention by 3 days so the daily
-- Ket.AI.Jobs.PruneBodies still finds the object keys to delete.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_bodies {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), request_id UUID, user_id UUID,
  request String CODEC(ZSTD(1)), response String CODEC(ZSTD(1)),
  request_ref String, response_ref String,
  response_kind LowCardinality(String),
  redactions Map(LowCardinality(String), UInt16),
  body_retention_days UInt16
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, request_id)
TTL toDateTime(ts) + toIntervalDay(body_retention_days + if(request_ref != '' OR response_ref != '', 3, 0))
SETTINGS non_replicated_deduplication_window = 1000;

-- Spend per UTC day (§17.2, dashboards and long ranges). Zero UUID = none (OD-65).
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_spend_daily {on_cluster}
(
  env_id UUID, day Date, key_id UUID, user_id UUID, alias_id UUID,
  provider_id UUID, model_kind LowCardinality(String), upstream_model LowCardinality(String),
  requests SimpleAggregateFunction(sum, UInt64), tokens SimpleAggregateFunction(sum, UInt64),
  cost_micros SimpleAggregateFunction(sum, UInt64), cache_read SimpleAggregateFunction(sum, UInt64)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.ai_spend_daily_mv {on_cluster} TO {database}.ai_spend_daily AS
SELECT env_id, toDate(ts) AS day, key_id, user_id, alias_id, provider_connection_id AS provider_id, model_kind,
  resolved_model AS upstream_model, count() AS requests,
  sum(toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens) AS tokens,
  sum(toUInt64(greatest(cost_micros, 0))) AS cost_micros, sum(toUInt64(cache_read_tokens)) AS cache_read
FROM {database}.ai_requests
GROUP BY env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model;

-- Spend per 15 minutes (in place of the plan's hourly rollup, 01 §4.9): every timezone offset is a multiple of
-- 15 minutes, so a sum of these buckets is exact for every calendar window in any project timezone.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_spend_15m {on_cluster}
(
  env_id UUID, bucket DateTime('UTC'), key_id UUID, user_id UUID, alias_id UUID,
  provider_id UUID, model_kind LowCardinality(String), upstream_model LowCardinality(String),
  requests SimpleAggregateFunction(sum, UInt64), tokens SimpleAggregateFunction(sum, UInt64),
  cost_micros SimpleAggregateFunction(sum, UInt64), cache_read SimpleAggregateFunction(sum, UInt64)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(bucket)
ORDER BY (env_id, bucket, key_id, user_id, alias_id, provider_id, model_kind, upstream_model);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.ai_spend_15m_mv {on_cluster} TO {database}.ai_spend_15m AS
SELECT env_id, toStartOfFifteenMinutes(ts) AS bucket, key_id, user_id, alias_id,
  provider_connection_id AS provider_id, model_kind, resolved_model AS upstream_model, count() AS requests,
  sum(toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens) AS tokens,
  sum(toUInt64(greatest(cost_micros, 0))) AS cost_micros, sum(toUInt64(cache_read_tokens)) AS cache_read
FROM {database}.ai_requests
GROUP BY env_id, bucket, key_id, user_id, alias_id, provider_id, model_kind, upstream_model;
