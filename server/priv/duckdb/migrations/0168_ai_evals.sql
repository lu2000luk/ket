-- DuckDB schema of priv/ch/migrations/0168_ai_evals.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: false
-- ket:dsr exempt=no-user-column (eval rows expire after 90 days)
CREATE TABLE IF NOT EXISTS {database}.ai_eval_results
(
  "env_id"              UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "ts"                  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "run_id"              VARCHAR DEFAULT '',
  "online_eval_id"      VARCHAR DEFAULT '',
  "item_id"             VARCHAR DEFAULT '',
  "request_id"          VARCHAR DEFAULT '',
  "subject"             VARCHAR DEFAULT '',
  "subject_index"       UTINYINT DEFAULT 0,
  "evaluator_id"        VARCHAR DEFAULT '',
  "evaluator_kind"      VARCHAR DEFAULT '',
  "score"               DOUBLE,
  "passed"              UTINYINT,
  "reason"              VARCHAR DEFAULT '',
  "error"               VARCHAR DEFAULT '',
  "output"              VARCHAR DEFAULT '',
  "subject_cost_micros" BIGINT DEFAULT 0,
  "eval_cost_micros"    BIGINT DEFAULT 0,
  "latency_ms"          UINTEGER DEFAULT 0
);
