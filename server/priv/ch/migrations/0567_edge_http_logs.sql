-- Edge enrichment (27 §10.1, R-46, #567): one row per HTTP log of an edge (Railway's `httpLogs`) Ket fetched, for a
-- kept request trace (on demand or by the edge sync of Ket.Railway.Edge) or for a request Ket never saw (edge_only = 1:
-- 5xx during deploys, upstream connect errors, edge timeouts; or every log in the `all` sync mode). Written through
-- the edge WAL (record kind edge_http_log) by its own batcher (Ket.Ingest.Rows). request_id is Ket's req_ (16 bytes)
-- when a kept trace has this edge request id, else zero; user_id is copied from that trace (zero otherwise). A row
-- fetched again replaces it by key: the key is edge_request_id alone (Railway's ids are unique across envs), so an
-- edge-only row of Ket's own service (stored in the instance env) is replaced when its kept trace shows up in a later
-- run and the log is stored again in the trace's env. path has its query string
-- stripped; ip follows the env's ip_mode; upstream_errors and response_details are cut at 1 KiB. retention_days is
-- the matched trace's (else the env's request trace ttl_days). Erasure also removes rows whose request_id belongs to
-- an erased subject's request_traces rows (Ket.Compliance.DSR.CH linked tables).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.edge_http_logs {on_cluster}
(
  env_id UUID, edge_request_id String, ts DateTime64(3, 'UTC'), edge_kind LowCardinality(String), request_id UUID,
  user_id UUID, service_id String, deployment_id String, replica_id String, method LowCardinality(String),
  path String, host LowCardinality(String), status UInt16, total_ms Float32, upstream_ms Float32,
  edge_region LowCardinality(String), upstream_address String, upstream_proto LowCardinality(String),
  downstream_proto LowCardinality(String), upstream_errors String, response_details String, ip String,
  user_agent String, rx_bytes UInt64, tx_bytes UInt64, edge_only UInt8, retention_days UInt16,
  INDEX idx_request request_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toDate(ts)
ORDER BY (edge_request_id)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;
