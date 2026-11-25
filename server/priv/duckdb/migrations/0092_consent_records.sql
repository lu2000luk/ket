-- DuckDB schema of priv/ch/migrations/0092_consent_records.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id,anonymous_id,app_user_id mode=pseudonymize
CREATE TABLE IF NOT EXISTS {database}.consent_records
(
  "env_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"             TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "uuid"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "distinct_id"    VARCHAR DEFAULT '',
  "anonymous_id"   VARCHAR DEFAULT '',
  "app_user_id"    VARCHAR DEFAULT '',
  "session_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "consent"        USMALLINT DEFAULT 0,
  "purposes"       VARCHAR DEFAULT '',
  "policy_version" VARCHAR DEFAULT '',
  "banner_version" VARCHAR DEFAULT '',
  "source"         VARCHAR DEFAULT '',
  "gpc"            UTINYINT DEFAULT 0,
  "tcf"            VARCHAR DEFAULT '',
  "region"         VARCHAR DEFAULT '',
  "mode"           VARCHAR DEFAULT '',
  "received_at"    TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "retention_days" USMALLINT DEFAULT 0
);
