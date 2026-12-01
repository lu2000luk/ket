-- DuckDB schema of priv/ch/migrations/0094_retention.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete_objects_then_rows
CREATE TABLE IF NOT EXISTS {database}.object_refs
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "kind"           VARCHAR DEFAULT '',
  "ts"             TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "key"            VARCHAR DEFAULT '',
  "size"           UBIGINT DEFAULT 0,
  "owner_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "app_user_id"    VARCHAR DEFAULT '',
  "anonymous_id"   VARCHAR DEFAULT '',
  "encrypted_kid"  VARCHAR DEFAULT '',
  "retention_days" USMALLINT DEFAULT 0
);
