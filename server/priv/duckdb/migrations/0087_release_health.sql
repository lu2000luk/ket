-- DuckDB schema of priv/ch/migrations/0087_release_health.sql (11 §6.1): tables at their final ClickHouse columns.
-- Rollups release_health_daily_mv run in the writer (Ket.Analytics.Rollups, 11 §7.2).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.release_sessions
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "release"        VARCHAR DEFAULT '',
  "ts"             TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "session_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "client_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "status"         ENUM('ok', 'exited', 'errored', 'abnormal', 'crashed') DEFAULT 'ok',
  "seq"            UINTEGER DEFAULT 0,
  "errors"         USMALLINT DEFAULT 0,
  "duration_ms"    UINTEGER DEFAULT 0,
  "retention_days" USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "release", "session_id", "seq")
);

-- ket:sql_exposed: false
-- ket:dsr exempt=aggregate (uniq sketches only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.release_health_daily
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "release"             VARCHAR DEFAULT '',
  "client_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "day"                 DATE DEFAULT '1970-01-01',
  "sessions"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "sessions__seed"      UBIGINT DEFAULT 0,
  "errored"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "errored__seed"       UBIGINT DEFAULT 0,
  "abnormal"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "abnormal__seed"      UBIGINT DEFAULT 0,
  "crashed"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "crashed__seed"       UBIGINT DEFAULT 0,
  "users"               UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "users__seed"         UBIGINT DEFAULT 0,
  "crashed_users"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "crashed_users__seed" UBIGINT DEFAULT 0,
  "retention_days"      USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "release", "client_id", "day", "sessions", "errored", "abnormal", "crashed", "users", "crashed_users")
);
