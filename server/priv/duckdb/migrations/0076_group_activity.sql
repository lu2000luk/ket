-- DuckDB schema of priv/ch/migrations/0076_group_activity.sql (11 §6.1): tables at their final ClickHouse columns.
-- Rollups group_activity_mv run in the writer (Ket.Analytics.Rollups, 11 §7.2).

-- ket:sql_exposed: false
-- ket:dsr exempt=group-data (keyed by group; the users column is a uniq sketch without raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.group_activity
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "group_type_index" UTINYINT DEFAULT 0,
  "group_key"        VARCHAR DEFAULT '',
  "first_seen"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_seen"        TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "event_count"      UBIGINT DEFAULT 0,
  "users"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "users__seed"      UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "group_type_index", "group_key", "users")
);
