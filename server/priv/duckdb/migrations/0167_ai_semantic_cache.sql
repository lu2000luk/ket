-- DuckDB schema of priv/ch/migrations/0167_ai_semantic_cache.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_semantic_cache
(
  "env_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "partition"   VARCHAR DEFAULT '',
  "model"       VARCHAR DEFAULT '',
  "app_user_id" VARCHAR DEFAULT '',
  "embedding"   FLOAT[] DEFAULT [],
  "value"       VARCHAR DEFAULT '',
  "created_at"  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "expires_at"  TIMESTAMP DEFAULT '1970-01-01 00:00:00'
);
