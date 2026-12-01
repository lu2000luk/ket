-- DuckDB schema of priv/ch/migrations/0178_user_platforms.sql (11 §6.1): the table at its final ClickHouse columns.
-- The rollup user_platforms_mv runs in the writer (Ket.Analytics.Rollups, 11 §7.2), as do this version's users_mv
-- and user_devices_mv changes (latest non-empty values). A DuckDB database starts at the final schema, so the
-- ClickHouse backfill and repair statements have no twin here.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_platforms
(
  "env_id"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"            UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "os"                 VARCHAR DEFAULT '',
  "lib"                VARCHAR DEFAULT '',
  "first_seen"         TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_seen"          TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "event_count"        UBIGINT DEFAULT 0,
  "os_version"         VARCHAR DEFAULT '',
  "os_version__k"      TIMESTAMP DEFAULT '-infinity',
  "device_type"        VARCHAR DEFAULT '',
  "device_type__k"     TIMESTAMP DEFAULT '-infinity',
  "device_model"       VARCHAR DEFAULT '',
  "device_model__k"    TIMESTAMP DEFAULT '-infinity',
  "browser"            VARCHAR DEFAULT '',
  "browser__k"         TIMESTAMP DEFAULT '-infinity',
  "browser_version"    VARCHAR DEFAULT '',
  "browser_version__k" TIMESTAMP DEFAULT '-infinity',
  "lib_version"        VARCHAR DEFAULT '',
  "lib_version__k"     TIMESTAMP DEFAULT '-infinity',
  "app_version"        VARCHAR DEFAULT '',
  "app_version__k"     TIMESTAMP DEFAULT '-infinity',
  "retention_days"     USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "user_id", "os", "lib")
);
