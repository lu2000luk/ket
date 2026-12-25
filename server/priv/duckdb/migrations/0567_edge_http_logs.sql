-- DuckDB schema of priv/ch/migrations/0567_edge_http_logs.sql (11 §6.1): the ClickHouse sort key is the primary key,
-- so a log fetched again replaces its row (Ket.Analytics.DuckDB.Layout `:replace`, like the ReplacingMergeTree); the
-- Janitor expires rows per retention_days.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.edge_http_logs
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "edge_request_id"  VARCHAR DEFAULT '',
  "ts"               TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "edge_kind"        VARCHAR DEFAULT '',
  "request_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "service_id"       VARCHAR DEFAULT '',
  "deployment_id"    VARCHAR DEFAULT '',
  "replica_id"       VARCHAR DEFAULT '',
  "method"           VARCHAR DEFAULT '',
  "path"             VARCHAR DEFAULT '',
  "host"             VARCHAR DEFAULT '',
  "status"           USMALLINT DEFAULT 0,
  "total_ms"         FLOAT DEFAULT 0,
  "upstream_ms"      FLOAT DEFAULT 0,
  "edge_region"      VARCHAR DEFAULT '',
  "upstream_address" VARCHAR DEFAULT '',
  "upstream_proto"   VARCHAR DEFAULT '',
  "downstream_proto" VARCHAR DEFAULT '',
  "upstream_errors"  VARCHAR DEFAULT '',
  "response_details" VARCHAR DEFAULT '',
  "ip"               VARCHAR DEFAULT '',
  "user_agent"       VARCHAR DEFAULT '',
  "rx_bytes"         UBIGINT DEFAULT 0,
  "tx_bytes"         UBIGINT DEFAULT 0,
  "edge_only"        UTINYINT DEFAULT 0,
  "retention_days"   USMALLINT DEFAULT 0,
  "cache_status"     VARCHAR DEFAULT '',
  "security_action"  VARCHAR DEFAULT '',
  "worker_script"    VARCHAR DEFAULT '',
  PRIMARY KEY ("edge_request_id")
);
