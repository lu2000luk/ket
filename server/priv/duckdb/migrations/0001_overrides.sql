-- DuckDB schema of priv/ch/migrations/0001_overrides.sql (11 §6.1): tables at their final ClickHouse columns.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=from_user_id,to_user_id,from_distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_id_overrides
(
  "env_id"           UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "from_user_id"     UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "to_user_id"       UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "from_distinct_id" VARCHAR DEFAULT '',
  "reason"           ENUM('identify', 'alias', 'merge', 'chain_flatten') DEFAULT 'identify',
  "version"          UBIGINT DEFAULT 0,
  "squashed"         UTINYINT DEFAULT 0,
  "is_deleted"       UTINYINT DEFAULT 0,
  "created_at"       TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  PRIMARY KEY ("env_id", "from_user_id")
);

-- DuckDB only (11 §4.4): the insert-token ledger. A batch and its token commit in one transaction, so a replayed
-- batch (same token) is a no-op; Ket.Analytics.Janitor drops tokens older than 7 days.
CREATE TABLE IF NOT EXISTS {database}.ket_insert_tokens
(
  token       VARCHAR PRIMARY KEY,
  inserted_at TIMESTAMP NOT NULL
);

-- DuckDB only (#195, 11 §4.4): tables a DELETE removed rows from since their last rewrite. The physical purge
-- (`purge_physical/2`) rewrites only these, so erased rows leave the file's blocks.
CREATE TABLE IF NOT EXISTS {database}.ket_purge_pending
(
  table_name VARCHAR PRIMARY KEY,
  marked_at  TIMESTAMP NOT NULL
);

-- One row per key at its latest version (the table keeps only that row); an unmerged id maps to itself.
CREATE OR REPLACE VIEW {database}.user_id_overrides_latest AS
SELECT env_id, from_user_id,
  CASE WHEN is_deleted = 1 THEN from_user_id ELSE to_user_id END AS to_user_id,
  created_at
FROM {database}.user_id_overrides;

-- The ClickHouse dictionary's content (11 §4.1): every key's latest mapping. A view over the versioned table, so
-- the overrides writer and the squash need no second write and it cannot drift.
CREATE OR REPLACE VIEW {database}.user_overrides_map AS
SELECT env_id, from_user_id, to_user_id FROM {database}.user_id_overrides_latest;

-- Canonical id (the ClickHouse ket_canon UDF over the dictionary): a macro the planner decorrelates to a join.
CREATE OR REPLACE MACRO {database}.ket_canon(u) AS
  coalesce((SELECT any_value(m.to_user_id) FROM {database}.user_overrides_map AS m WHERE m.from_user_id = u), u);
