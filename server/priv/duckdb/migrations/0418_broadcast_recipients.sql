-- DuckDB schema of priv/ch/migrations/0418_broadcast_recipients.sql (11 §6.1): the ClickHouse sort key is the
-- primary key (`INSERT OR REPLACE` keeps one row per run, slot and user); the Janitor expires rows per
-- retention_days.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.broadcast_recipients
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "run_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "journey_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "phase"          VARCHAR DEFAULT '',
  "variant"        VARCHAR DEFAULT '',
  "slot_at"        TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "planned_at"     TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_days" USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "run_id", "slot_at", "user_id")
);
