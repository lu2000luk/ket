-- DuckDB schema of priv/ch/migrations/0079_ai_logging.sql (11 §6.1): tables at their final ClickHouse columns.
-- Rollups ai_spend_daily_mv, ai_spend_15m_mv run in the writer (Ket.Analytics.Rollups, 11 §7.2).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_bodies
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "request_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"             UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "request"             BLOB DEFAULT '',
  "response"            BLOB DEFAULT '',
  "request_ref"         VARCHAR DEFAULT '',
  "response_ref"        VARCHAR DEFAULT '',
  "response_kind"       VARCHAR DEFAULT '',
  "redactions"          MAP(VARCHAR, USMALLINT) DEFAULT MAP {},
  "body_retention_days" USMALLINT DEFAULT 0
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_spend_daily
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "day"            DATE DEFAULT '1970-01-01',
  "key_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "alias_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "provider_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "model_kind"     VARCHAR DEFAULT '',
  "upstream_model" VARCHAR DEFAULT '',
  "requests"       UBIGINT DEFAULT 0,
  "tokens"         UBIGINT DEFAULT 0,
  "cost_micros"    UBIGINT DEFAULT 0,
  "cache_read"     UBIGINT DEFAULT 0,
  "app"            VARCHAR DEFAULT '',
  PRIMARY KEY ("env_id", "day", "key_id", "user_id", "alias_id", "provider_id", "model_kind", "upstream_model", "app")
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_spend_15m
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "bucket"         TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "key_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "alias_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "provider_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "model_kind"     VARCHAR DEFAULT '',
  "upstream_model" VARCHAR DEFAULT '',
  "requests"       UBIGINT DEFAULT 0,
  "tokens"         UBIGINT DEFAULT 0,
  "cost_micros"    UBIGINT DEFAULT 0,
  "cache_read"     UBIGINT DEFAULT 0,
  "app"            VARCHAR DEFAULT '',
  PRIMARY KEY ("env_id", "bucket", "key_id", "user_id", "alias_id", "provider_id", "model_kind", "upstream_model", "app")
);
