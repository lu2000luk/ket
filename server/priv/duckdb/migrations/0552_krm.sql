-- DuckDB schema of priv/ch/migrations/0552_krm.sql (11 §6.1): the ClickHouse sort keys are the primary keys, so a
-- re-written sample replaces its row (Ket.Analytics.DuckDB.Layout `:replace`), and rollups and series upsert by
-- version / last_seen like the ReplacingMergeTrees. Rows expire by retention_h through the Janitor.
-- otel_logs.source is in the otel_logs CREATE of 0235 (a DuckDB database starts at the final schema); the ALTER at
-- the end adds it to a database created before.

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_samples
(
  "env_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "monitor_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "metric"      VARCHAR DEFAULT '',
  "series_hash" UBIGINT DEFAULT 0,
  "ts"          TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "labels"      MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "kind"        VARCHAR DEFAULT '',
  "value"       DOUBLE DEFAULT 0,
  "v_min"       DOUBLE,
  "v_max"       DOUBLE,
  "v_p95"       DOUBLE,
  "v_count"     UINTEGER DEFAULT 0,
  "retention_h" UINTEGER DEFAULT 0,
  PRIMARY KEY ("env_id", "monitor_id", "metric", "series_hash", "ts")
);

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_rollups
(
  "env_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "monitor_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "res"         UINTEGER DEFAULT 0,
  "metric"      VARCHAR DEFAULT '',
  "series_hash" UBIGINT DEFAULT 0,
  "ts"          TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "labels"      MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "kind"        VARCHAR DEFAULT '',
  "v_min"       DOUBLE DEFAULT 0,
  "v_max"       DOUBLE DEFAULT 0,
  "v_sum"       DOUBLE DEFAULT 0,
  "v_count"     UBIGINT DEFAULT 0,
  "v_first"     DOUBLE DEFAULT 0,
  "v_last"      DOUBLE DEFAULT 0,
  "v_p95"       DOUBLE DEFAULT 0,
  "approx"      UTINYINT DEFAULT 0,
  "hist"        UINTEGER[] DEFAULT [],
  "hist_offset" INTEGER DEFAULT 0,
  "retention_h" UINTEGER DEFAULT 0,
  "version"     UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "monitor_id", "res", "metric", "series_hash", "ts")
);

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_series
(
  "env_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "metric"      VARCHAR DEFAULT '',
  "series_hash" UBIGINT DEFAULT 0,
  "monitor_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "labels"      MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "kind"        VARCHAR DEFAULT '',
  "unit"        VARCHAR DEFAULT '',
  "first_seen"  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_seen"   TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_h" UINTEGER DEFAULT 0,
  PRIMARY KEY ("env_id", "metric", "series_hash")
);

ALTER TABLE {database}.otel_logs ADD COLUMN IF NOT EXISTS "source" VARCHAR DEFAULT '';
