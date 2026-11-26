-- DuckDB schema of priv/ch/migrations/0150_behavior.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_behavior_vectors
(
  "env_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "space_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "model_version" UINTEGER DEFAULT 0,
  "window_end"    DATE DEFAULT '1970-01-01',
  "user_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "vec"           FLOAT[] DEFAULT [],
  "cluster"       USMALLINT DEFAULT 0,
  "version"       UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "space_id", "user_id")
);
