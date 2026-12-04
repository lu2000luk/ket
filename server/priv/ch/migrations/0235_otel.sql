-- OpenTelemetry receiver (12 §6.2, #235): customer traces, logs and metrics from `POST /otlp/v1/{traces,logs,metrics}`,
-- written through the edge WAL by their own batchers (Ket.Otel, Ket.Ingest.Rows). Ids are lowercase hex (trace 32,
-- span 16 characters; '' when absent) so they join ai_requests.trace_id and crash_occurrences.trace_id as text.
-- Attributes, span events and links are JSON text (values that passed the env's PII policy and the limits); metric
-- point attributes are a Map, so a series is (name, series_hash) with the hash over its sorted attributes.
-- ts is the start (spans) or event time (logs, points) at millisecond precision; start_ns / time_ns keep the
-- nanoseconds for waterfalls. user_id is derived from ket.anonymous_id (anonymous), else ket.distinct_id, user.id or
-- enduser.id (app user), span attributes before resource attributes (02 §8.1). identity_verified = 1 for sk traffic.
-- Retention: kind `otel` (spans, traces, logs; 14 days) and `otel_metrics` (90 days), stamped per row.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_spans {on_cluster}
(
  env_id UUID, service_name LowCardinality(String), ts DateTime64(3, 'UTC'),
  end_ts DateTime64(3, 'UTC'), start_ns UInt64, duration_ns UInt64,
  trace_id String, span_id String, parent_span_id String, trace_state String, flags UInt32,
  name String, kind UInt8, status_code UInt8, status_message String,
  scope_name LowCardinality(String), scope_version LowCardinality(String),
  resource_attrs String CODEC(ZSTD(3)), attrs String CODEC(ZSTD(3)),
  events String CODEC(ZSTD(3)), links String CODEC(ZSTD(3)), dropped UInt32,
  user_id UUID, distinct_id String, session_id UUID, identity_verified UInt8,
  retention_days UInt16,
  INDEX idx_trace trace_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, service_name, ts)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;

-- One row per (trace, day of its spans, user) from otel_spans; reads merge the rows of a trace (GROUP BY trace_id:
-- min start, max end, argMinMerge root, sums). The root is the earliest span without a parent.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_traces {on_cluster}
(
  env_id UUID, day Date, trace_id String, user_id UUID,
  start_ts       SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  end_ts         SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  root_service   AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  root_name      AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  span_count     SimpleAggregateFunction(sum, UInt64),
  error_count    SimpleAggregateFunction(sum, UInt64),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, day, trace_id, user_id)
TTL toDate(least(toDate32(day) + toIntervalDay(retention_days), toDate32(65535)));

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.otel_traces_mv {on_cluster} TO {database}.otel_traces AS
SELECT e.env_id AS env_id, toDate(e.ts) AS day, e.trace_id AS trace_id, e.user_id AS user_id,
       min(e.ts) AS start_ts, max(e.end_ts) AS end_ts,
       argMinStateIf(e.service_name, e.ts, e.parent_span_id = '') AS root_service,
       argMinStateIf(e.name, e.ts, e.parent_span_id = '') AS root_name,
       count() AS span_count, countIf(e.status_code = 2) AS error_count,
       max(e.retention_days) AS retention_days
FROM {database}.otel_spans AS e
GROUP BY env_id, day, trace_id, user_id;

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_logs {on_cluster}
(
  env_id UUID, service_name LowCardinality(String), ts DateTime64(3, 'UTC'),
  observed_ts DateTime64(3, 'UTC'), time_ns UInt64,
  severity_number UInt8, severity_text LowCardinality(String), body String CODEC(ZSTD(3)),
  event_name LowCardinality(String), trace_id String, span_id String, flags UInt32,
  scope_name LowCardinality(String), resource_attrs String CODEC(ZSTD(3)), attrs String CODEC(ZSTD(3)),
  dropped UInt32,
  user_id UUID, distinct_id String, session_id UUID, identity_verified UInt8,
  retention_days UInt16,
  INDEX idx_body body TYPE tokenbf_v1(32768, 3, 0) GRANULARITY 4,
  INDEX idx_trace trace_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, service_name, ts)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;

-- One row per data point. kind: gauge, sum, histogram, exp_histogram, summary; temporality 0 unspecified, 1 delta,
-- 2 cumulative. Histograms: bucket_bounds / bucket_counts (explicit); exponential: exp_scale, exp_zero_count and the
-- positive buckets in bucket_counts from exp_offset, the negative ones in exp_negative_counts from
-- exp_negative_offset. Summaries: quantiles with quantile_values. value is the gauge / sum point.
-- ket:sql_exposed: false
-- ket:dsr exempt=aggregate (metric points; attributes pass the env's PII policy at ingest)
CREATE TABLE IF NOT EXISTS {database}.otel_metrics {on_cluster}
(
  env_id UUID, name LowCardinality(String), series_hash UInt64, ts DateTime64(3, 'UTC'),
  start_ts DateTime64(3, 'UTC'), service_name LowCardinality(String), kind LowCardinality(String),
  unit LowCardinality(String), temporality UInt8, monotonic UInt8,
  attrs Map(String, String), resource_attrs String CODEC(ZSTD(3)), scope_name LowCardinality(String),
  value Float64, count UInt64, sum Float64, min Float64, max Float64,
  bucket_bounds Array(Float64), bucket_counts Array(UInt64),
  exp_scale Int32, exp_zero_count UInt64, exp_offset Int32, exp_negative_offset Int32,
  exp_negative_counts Array(UInt64),
  quantiles Array(Float64), quantile_values Array(Float64),
  flags UInt32, retention_days UInt16
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, name, series_hash, ts)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;

-- 12 §6.2 linking: the inbound `traceparent` span of an AI proxy request (its trace id is ai_requests.trace_id) and
-- the trace id of a crash (Sentry `contexts.trace.trace_id`).
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS span_id String;

ALTER TABLE {database}.crash_occurrences {on_cluster} ADD COLUMN IF NOT EXISTS trace_id String;
