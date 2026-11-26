-- DuckDB schema of priv/ch/migrations/0160_flag_eval_counts.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (per-minute counts per flag, variant and source; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.flag_eval_counts
(
  "env_id"   UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "flag_key" VARCHAR DEFAULT '',
  "variant"  VARCHAR DEFAULT '',
  "source"   VARCHAR DEFAULT '',
  "evals"    UBIGINT DEFAULT 0,
  PRIMARY KEY ("env_id", "flag_key", "ts", "variant", "source")
);
