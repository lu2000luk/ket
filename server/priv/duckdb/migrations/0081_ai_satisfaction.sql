-- DuckDB schema of priv/ch/migrations/0081_ai_satisfaction.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_satisfaction_estimates
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "project_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"               TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "message_id"       VARCHAR DEFAULT '',
  "conversation_id"  VARCHAR DEFAULT '',
  "user_id"          UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "alias_id"         UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "upstream_model"   VARCHAR DEFAULT '',
  "msg_ts"           TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "stage"            VARCHAR DEFAULT '',
  "model_version"    VARCHAR DEFAULT '',
  "score"            FLOAT DEFAULT 0,
  "predicted_rating" UTINYINT DEFAULT 0,
  "predicted_value"  VARCHAR DEFAULT '',
  "confidence"       FLOAT DEFAULT 0,
  "top_factors"      MAP(VARCHAR, FLOAT) DEFAULT MAP {},
  "features"         MAP(VARCHAR, FLOAT) DEFAULT MAP {},
  "explicit_rating"  UTINYINT,
  "label"            FLOAT,
  "label_weight"     FLOAT DEFAULT 0,
  "judge"            UTINYINT DEFAULT 0,
  "updates"          UTINYINT DEFAULT 0,
  "retention_days"   USMALLINT DEFAULT 0,
  PRIMARY KEY ("env_id", "message_id")
);
