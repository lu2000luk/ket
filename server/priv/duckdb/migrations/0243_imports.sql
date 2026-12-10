-- DuckDB schema of priv/ch/migrations/0243_imports.sql (11 §6.1): `events.source` is in the events CREATE of 0002 (a
-- DuckDB database starts at the final schema); the ClickHouse sort key of imported_aggregates is the primary key, so
-- a write upserts by version like the ReplacingMergeTree.

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregates per metric and dimension from other analytics tools; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.imported_aggregates
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "integration_id" VARCHAR DEFAULT '',
  "source"         VARCHAR DEFAULT '',
  "metric"         VARCHAR DEFAULT '',
  "bucket_start"   TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "bucket_seconds" UINTEGER DEFAULT 0,
  "dims"           VARCHAR DEFAULT '{}',
  "value"          DOUBLE DEFAULT 0,
  "version"        UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "integration_id", "metric", "dims", "bucket_start")
);
