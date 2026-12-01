-- DuckDB schema of priv/ch/migrations/0004_sessions_rollups.sql (11 §6.1): tables at their final ClickHouse columns.
-- Rollups sessions_mv, event_hourly_mv, web_hourly_mv run in the writer (Ket.Analytics.Rollups, 11 §7.2).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.sessions
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "session_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "start_ts"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "end_ts"              TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "event_count"         UBIGINT DEFAULT 0,
  "pageview_count"      UBIGINT DEFAULT 0,
  "screen_count"        UBIGINT DEFAULT 0,
  "autocapture_count"   UBIGINT DEFAULT 0,
  "rageclick_count"     UBIGINT DEFAULT 0,
  "entry_url"           VARCHAR DEFAULT '',
  "entry_url__k"        TIMESTAMP DEFAULT 'infinity',
  "exit_url"            VARCHAR DEFAULT '',
  "exit_url__k"         TIMESTAMP DEFAULT '-infinity',
  "entry_pathname"      VARCHAR DEFAULT '',
  "entry_pathname__k"   TIMESTAMP DEFAULT 'infinity',
  "referring_domain"    VARCHAR DEFAULT '',
  "referring_domain__k" TIMESTAMP DEFAULT 'infinity',
  "utm_source"          VARCHAR DEFAULT '',
  "utm_source__k"       TIMESTAMP DEFAULT 'infinity',
  "utm_medium"          VARCHAR DEFAULT '',
  "utm_medium__k"       TIMESTAMP DEFAULT 'infinity',
  "utm_campaign"        VARCHAR DEFAULT '',
  "utm_campaign__k"     TIMESTAMP DEFAULT 'infinity',
  "country_code"        VARCHAR DEFAULT '',
  "country_code__k"     TIMESTAMP DEFAULT 'infinity',
  "device_type"         VARCHAR DEFAULT '',
  "device_type__k"      TIMESTAMP DEFAULT 'infinity',
  "os"                  VARCHAR DEFAULT '',
  "os__k"               TIMESTAMP DEFAULT 'infinity',
  "browser"             VARCHAR DEFAULT '',
  "browser__k"          TIMESTAMP DEFAULT 'infinity',
  "app_version"         VARCHAR DEFAULT '',
  "app_version__k"      TIMESTAMP DEFAULT '-infinity',
  "client_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "is_bot"              UTINYINT DEFAULT 0,
  "retention_days"      USMALLINT DEFAULT 0,
  "utm_content"         VARCHAR DEFAULT '',
  "utm_content__k"      TIMESTAMP DEFAULT 'infinity',
  "utm_term"            VARCHAR DEFAULT '',
  "utm_term__k"         TIMESTAMP DEFAULT 'infinity',
  "region"              VARCHAR DEFAULT '',
  "region__k"           TIMESTAMP DEFAULT 'infinity',
  "city"                VARCHAR DEFAULT '',
  "city__k"             TIMESTAMP DEFAULT 'infinity',
  "locale"              VARCHAR DEFAULT '',
  "locale__k"           TIMESTAMP DEFAULT 'infinity',
  "host"                VARCHAR DEFAULT '',
  "host__k"             TIMESTAMP DEFAULT 'infinity',
  "screen"              VARCHAR DEFAULT '',
  "screen__k"           TIMESTAMP DEFAULT 'infinity',
  "click_id"            VARCHAR DEFAULT '',
  "click_id__k"         TIMESTAMP DEFAULT 'infinity',
  "entry_page"          VARCHAR DEFAULT '',
  "entry_page__k"       TIMESTAMP DEFAULT 'infinity',
  "exit_page"           VARCHAR DEFAULT '',
  "exit_page__k"        TIMESTAMP DEFAULT '-infinity',
  PRIMARY KEY ("env_id", "session_id")
);

-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketch only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.event_hourly
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "event"          VARCHAR DEFAULT '',
  "hour"           TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "count"          UBIGINT DEFAULT 0,
  "users"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "users__seed"    UBIGINT DEFAULT 0,
  "retention_days" USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "event", "hour", "users")
);

-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketches only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.web_hourly
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "hour"             TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "host"             VARCHAR DEFAULT '',
  "pathname"         VARCHAR DEFAULT '',
  "referring_domain" VARCHAR DEFAULT '',
  "utm_source"       VARCHAR DEFAULT '',
  "utm_medium"       VARCHAR DEFAULT '',
  "utm_campaign"     VARCHAR DEFAULT '',
  "country_code"     VARCHAR DEFAULT '',
  "device_type"      VARCHAR DEFAULT '',
  "browser"          VARCHAR DEFAULT '',
  "os"               VARCHAR DEFAULT '',
  "pageviews"        UBIGINT DEFAULT 0,
  "visitors"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "visitors__seed"   UBIGINT DEFAULT 0,
  "sessions"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "sessions__seed"   UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "hour", "host", "pathname", "referring_domain", "utm_source", "country_code", "device_type", "visitors", "sessions")
);
