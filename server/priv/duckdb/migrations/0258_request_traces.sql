-- DuckDB schema of priv/ch/migrations/0258_request_traces.sql (11 §6.1). As built (#258): no ART index (like 0235's
-- otel tables): every read is bounded by env_id and a ts range (a req_/air_ id names its own ±5 minutes), so the
-- zonemaps of the insertion-ordered row groups prune it; the Janitor expires rows per retention_days.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.request_traces
(
  "env_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "request_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "trace_id"          VARCHAR DEFAULT '',
  "root_span_id"      VARCHAR DEFAULT '',
  "client_request_id" VARCHAR DEFAULT '',
  "type"              VARCHAR DEFAULT '',
  "route"             VARCHAR DEFAULT '',
  "method"            VARCHAR DEFAULT '',
  "op"                VARCHAR DEFAULT '',
  "listener"          VARCHAR DEFAULT '',
  "status"            USMALLINT DEFAULT 0,
  "error_code"        VARCHAR DEFAULT '',
  "duration_us"       UBIGINT DEFAULT 0,
  "ttfb_us"           UBIGINT DEFAULT 0,
  "post_us"           UBIGINT DEFAULT 0,
  "bytes_in"          UBIGINT DEFAULT 0,
  "bytes_out"         UBIGINT DEFAULT 0,
  "ip"                VARCHAR DEFAULT '',
  "country"           VARCHAR DEFAULT '',
  "region"            VARCHAR DEFAULT '',
  "city"              VARCHAR DEFAULT '',
  "asn"               UINTEGER DEFAULT 0,
  "user_agent"        VARCHAR DEFAULT '',
  "user_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"       VARCHAR DEFAULT '',
  "key_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "member_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ai_request_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "model"             VARCHAR DEFAULT '',
  "alias"             VARCHAR DEFAULT '',
  "provider"          VARCHAR DEFAULT '',
  "ai_cache"          VARCHAR DEFAULT '',
  "script_ids"        UUID[] DEFAULT [],
  "invocation_ids"    UUID[] DEFAULT [],
  "cache_hits"        VARCHAR[] DEFAULT [],
  "links"             VARCHAR[] DEFAULT [],
  "span_count"        UINTEGER DEFAULT 0,
  "error_count"       UINTEGER DEFAULT 0,
  "keep_reason"       VARCHAR DEFAULT '',
  "partial"           UTINYINT DEFAULT 0,
  "node"              VARCHAR DEFAULT '',
  "ket_version"       VARCHAR DEFAULT '',
  "retention_days"    USMALLINT DEFAULT 0,
  "source"            VARCHAR DEFAULT ''
);
