-- DuckDB schema of priv/ch/migrations/0003_user_store.sql (11 §6.1): tables at their final ClickHouse columns.
-- Rollups users_mv, user_event_counts_mv, user_devices_mv run in the writer (Ket.Analytics.Rollups, 11 §7.2).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_properties
(
  "env_id"      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "key"         VARCHAR DEFAULT '',
  "value"       VARCHAR DEFAULT '',
  "value_type"  ENUM('null', 'bool', 'int', 'float', 'string', 'array', 'object', 'datetime') DEFAULT 'null',
  "version"     UBIGINT DEFAULT 0,
  "is_deleted"  UTINYINT DEFAULT 0,
  "ts"          TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "source_uuid" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  PRIMARY KEY ("env_id", "user_id", "key")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.users
(
  "env_id"                      UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"                     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "first_seen"                  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_seen"                   TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "event_count"                 UBIGINT DEFAULT 0,
  "app_user_id"                 VARCHAR DEFAULT '',
  "app_user_id__k"              TIMESTAMP DEFAULT '-infinity',
  "last_country"                VARCHAR DEFAULT '',
  "last_country__k"             TIMESTAMP DEFAULT '-infinity',
  "last_os"                     VARCHAR DEFAULT '',
  "last_os__k"                  TIMESTAMP DEFAULT '-infinity',
  "last_app_version"            VARCHAR DEFAULT '',
  "last_app_version__k"         TIMESTAMP DEFAULT '-infinity',
  "initial_referring_domain"    VARCHAR DEFAULT '',
  "initial_referring_domain__k" TIMESTAMP DEFAULT 'infinity',
  "initial_utm_source"          VARCHAR DEFAULT '',
  "initial_utm_source__k"       TIMESTAMP DEFAULT 'infinity',
  "retention_days"              USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "user_id")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_event_counts
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "event"          VARCHAR DEFAULT '',
  "day"            DATE DEFAULT '1970-01-01',
  "count"          UBIGINT DEFAULT 0,
  "retention_days" USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "user_id", "event", "day")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_devices
(
  "env_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "device_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "first_seen"      TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "last_seen"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "event_count"     UBIGINT DEFAULT 0,
  "client_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "os"              VARCHAR DEFAULT '',
  "os__k"           TIMESTAMP DEFAULT '-infinity',
  "os_version"      VARCHAR DEFAULT '',
  "os_version__k"   TIMESTAMP DEFAULT '-infinity',
  "browser"         VARCHAR DEFAULT '',
  "browser__k"      TIMESTAMP DEFAULT '-infinity',
  "device_type"     VARCHAR DEFAULT '',
  "device_type__k"  TIMESTAMP DEFAULT '-infinity',
  "device_model"    VARCHAR DEFAULT '',
  "device_model__k" TIMESTAMP DEFAULT '-infinity',
  "app_version"     VARCHAR DEFAULT '',
  "app_version__k"  TIMESTAMP DEFAULT '-infinity',
  "retention_days"  USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "user_id", "device_id")
);

-- ket:sql_exposed: true
-- ket:dsr exempt=group-data (keyed by group, not by end user)
CREATE TABLE IF NOT EXISTS {database}.group_properties
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "group_type_index" UTINYINT DEFAULT 0,
  "group_key"        VARCHAR DEFAULT '',
  "key"              VARCHAR DEFAULT '',
  "value"            VARCHAR DEFAULT '',
  "value_type"       ENUM('null', 'bool', 'int', 'float', 'string', 'array', 'object', 'datetime') DEFAULT 'null',
  "version"          UBIGINT DEFAULT 0,
  "is_deleted"       UTINYINT DEFAULT 0,
  "ts"               TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  PRIMARY KEY ("env_id", "group_type_index", "group_key", "key")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.cohort_members
(
  "env_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "cohort_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "version"    UBIGINT DEFAULT 0,
  "is_deleted" UTINYINT DEFAULT 0,
  PRIMARY KEY ("env_id", "cohort_id", "user_id")
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_kv_changes
(
  "env_id"  UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"      TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "user_id" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "key"     VARCHAR DEFAULT '',
  "value"   VARCHAR DEFAULT '',
  "version" UBIGINT DEFAULT 0,
  "actor"   VARCHAR DEFAULT '',
  PRIMARY KEY ("env_id", "user_id", "key", "version")
);
