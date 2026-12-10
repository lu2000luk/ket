-- DuckDB schema of priv/ch/migrations/0235_otel.sql (11 §6.1): tables at their final ClickHouse columns.
-- The rollup otel_traces_mv runs in the writer (Ket.Analytics.Rollups, 11 §7.2). ai_requests.span_id and
-- crash_occurrences.trace_id are in the CREATE TABLEs of 0005 (a DuckDB database starts at the final schema).
-- 0397's source and integration_id are here too (#397).
-- As built (#235): no ART index on (env_id, trace_id); trace reads are time-bounded and use the zonemaps.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_spans
(
  "env_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "service_name"      VARCHAR DEFAULT '',
  "ts"                TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "end_ts"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "start_ns"          UBIGINT DEFAULT 0,
  "duration_ns"       UBIGINT DEFAULT 0,
  "trace_id"          VARCHAR DEFAULT '',
  "span_id"           VARCHAR DEFAULT '',
  "parent_span_id"    VARCHAR DEFAULT '',
  "trace_state"       VARCHAR DEFAULT '',
  "flags"             UINTEGER DEFAULT 0,
  "name"              VARCHAR DEFAULT '',
  "kind"              UTINYINT DEFAULT 0,
  "status_code"       UTINYINT DEFAULT 0,
  "status_message"    VARCHAR DEFAULT '',
  "scope_name"        VARCHAR DEFAULT '',
  "scope_version"     VARCHAR DEFAULT '',
  "resource_attrs"    VARCHAR DEFAULT '',
  "attrs"             VARCHAR DEFAULT '',
  "events"            VARCHAR DEFAULT '',
  "links"             VARCHAR DEFAULT '',
  "dropped"           UINTEGER DEFAULT 0,
  "user_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"       VARCHAR DEFAULT '',
  "session_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "identity_verified" UTINYINT DEFAULT 0,
  "retention_days"    USMALLINT DEFAULT 0,
  "source"            VARCHAR DEFAULT 'otlp',
  "integration_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000'
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_traces
(
  "env_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "day"             DATE DEFAULT '1970-01-01',
  "trace_id"        VARCHAR DEFAULT '',
  "user_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "start_ts"        TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "end_ts"          TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "root_service"    VARCHAR DEFAULT '',
  "root_service__k" TIMESTAMP DEFAULT 'infinity',
  "root_name"       VARCHAR DEFAULT '',
  "root_name__k"    TIMESTAMP DEFAULT 'infinity',
  "span_count"      UBIGINT DEFAULT 0,
  "error_count"     UBIGINT DEFAULT 0,
  "retention_days"  USMALLINT DEFAULT 0,
  "source"          VARCHAR DEFAULT '',
  PRIMARY KEY ("env_id", "day", "trace_id", "user_id")
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_logs
(
  "env_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "service_name"      VARCHAR DEFAULT '',
  "ts"                TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "observed_ts"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "time_ns"           UBIGINT DEFAULT 0,
  "severity_number"   UTINYINT DEFAULT 0,
  "severity_text"     VARCHAR DEFAULT '',
  "body"              VARCHAR DEFAULT '',
  "event_name"        VARCHAR DEFAULT '',
  "trace_id"          VARCHAR DEFAULT '',
  "span_id"           VARCHAR DEFAULT '',
  "flags"             UINTEGER DEFAULT 0,
  "scope_name"        VARCHAR DEFAULT '',
  "resource_attrs"    VARCHAR DEFAULT '',
  "attrs"             VARCHAR DEFAULT '',
  "dropped"           UINTEGER DEFAULT 0,
  "user_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"       VARCHAR DEFAULT '',
  "session_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "identity_verified" UTINYINT DEFAULT 0,
  "retention_days"    USMALLINT DEFAULT 0,
  "source"            VARCHAR DEFAULT 'otlp',
  "integration_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000'
);

-- ket:sql_exposed: false
-- ket:dsr exempt=aggregate (metric points; attributes pass the env's PII policy at ingest)
CREATE TABLE IF NOT EXISTS {database}.otel_metrics
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "name"                VARCHAR DEFAULT '',
  "series_hash"         UBIGINT DEFAULT 0,
  "ts"                  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "start_ts"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "service_name"        VARCHAR DEFAULT '',
  "kind"                VARCHAR DEFAULT '',
  "unit"                VARCHAR DEFAULT '',
  "temporality"         UTINYINT DEFAULT 0,
  "monotonic"           UTINYINT DEFAULT 0,
  "attrs"               MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "resource_attrs"      VARCHAR DEFAULT '',
  "scope_name"          VARCHAR DEFAULT '',
  "value"               DOUBLE DEFAULT 0,
  "count"               UBIGINT DEFAULT 0,
  "sum"                 DOUBLE DEFAULT 0,
  "min"                 DOUBLE DEFAULT 0,
  "max"                 DOUBLE DEFAULT 0,
  "bucket_bounds"       DOUBLE[] DEFAULT [],
  "bucket_counts"       UBIGINT[] DEFAULT [],
  "exp_scale"           INTEGER DEFAULT 0,
  "exp_zero_count"      UBIGINT DEFAULT 0,
  "exp_offset"          INTEGER DEFAULT 0,
  "exp_negative_offset" INTEGER DEFAULT 0,
  "exp_negative_counts" UBIGINT[] DEFAULT [],
  "quantiles"           DOUBLE[] DEFAULT [],
  "quantile_values"     DOUBLE[] DEFAULT [],
  "flags"               UINTEGER DEFAULT 0,
  "retention_days"      USMALLINT DEFAULT 0,
  "source"              VARCHAR DEFAULT 'otlp',
  "integration_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000'
);
