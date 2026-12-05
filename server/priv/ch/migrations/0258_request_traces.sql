-- Request analysis (13 §17, R-31, #258): one summary row per kept request; its spans are otel_spans rows with
-- service_name = 'ket' and scope_name = 'ket.request' (same trace_id). Written through the edge WAL (record kind
-- request_trace) by its own batcher (Ket.Traces.Store, Ket.Ingest.Rows). env_id is the zero UUID for requests that
-- name no environment. Ids: request_id / ai_request_id / key_id / member_id / user_id are the 16 bytes of the Ket
-- ids (req_ and air_ share the value), trace_id and root_span_id lowercase hex like otel_spans. ip follows the env's
-- ip_mode ('' when dropped), geo its geo_precision. links are `kind:id` strings (13 §15.5, at most 32). Times are
-- milliseconds (ts) and microseconds (durations). retention_days is the env's request trace ttl_days.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.request_traces {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), request_id UUID, trace_id String, root_span_id String,
  client_request_id String, type LowCardinality(String), route String, method LowCardinality(String),
  op LowCardinality(String), listener LowCardinality(String), status UInt16, error_code LowCardinality(String),
  duration_us UInt64, ttfb_us UInt64, post_us UInt64, bytes_in UInt64, bytes_out UInt64,
  ip String, country LowCardinality(String), region String, city String, asn UInt32, user_agent String,
  user_id UUID, distinct_id String, key_id UUID, member_id UUID, ai_request_id UUID,
  model LowCardinality(String), alias LowCardinality(String), provider LowCardinality(String),
  ai_cache LowCardinality(String), script_ids Array(UUID), invocation_ids Array(UUID), cache_hits Array(String),
  links Array(String), span_count UInt32, error_count UInt32, keep_reason LowCardinality(String), partial UInt8,
  node LowCardinality(String), ket_version LowCardinality(String), retention_days UInt16,
  INDEX idx_request request_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_trace trace_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_client client_request_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toDate(ts)
ORDER BY (env_id, ts)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;
