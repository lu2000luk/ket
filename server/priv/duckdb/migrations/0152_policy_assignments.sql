-- DuckDB schema of priv/ch/migrations/0152_policy_assignments.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.policy_assignments
(
  "env_id"        UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "policy_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "model_version" UINTEGER DEFAULT 0,
  "ts"            TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  "user_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "assignment"    MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "margin"        FLOAT DEFAULT 0,
  "sigma"         FLOAT DEFAULT 0,
  "cluster"       USMALLINT DEFAULT 0,
  "changed"       UTINYINT DEFAULT 0,
  "since"         TIMESTAMP DEFAULT '1970-01-01 00:00:00'
);
