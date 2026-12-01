-- DuckDB schema of priv/ch/migrations/0174_feedback_texts.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback_texts
(
  "env_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"              TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "feedback_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "app_user_id"     VARCHAR DEFAULT '',
  "anonymous_id"    VARCHAR DEFAULT '',
  "kind"            VARCHAR DEFAULT '',
  "rating"          SMALLINT,
  "source"          VARCHAR DEFAULT '',
  "sentiment_value" VARCHAR DEFAULT '',
  "sentiment_score" FLOAT,
  "message"         VARCHAR DEFAULT '',
  "embedding_model" VARCHAR DEFAULT '',
  "embedding"       FLOAT[] DEFAULT [],
  "version"         UINTEGER DEFAULT 0,
  "retention_days"  USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "ts", "feedback_id")
);
