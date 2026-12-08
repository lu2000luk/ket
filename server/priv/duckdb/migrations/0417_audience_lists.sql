-- DuckDB schema of priv/ch/migrations/0417_audience_lists.sql (11 §6.1): the ClickHouse sort key is the primary
-- key (`INSERT OR REPLACE` keeps one row per list, import and user).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.audience_list_members
(
  "env_id"    UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "list_id"   UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "import_id" UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "user_id"   UUID DEFAULT '00000000-0000-0000-0000-000000000000',
  "id_hash"   VARCHAR DEFAULT '',
  "attrs"     MAP(VARCHAR, VARCHAR) DEFAULT MAP {},
  "added_at"  TIMESTAMP DEFAULT '1970-01-01 00:00:00',
  PRIMARY KEY ("env_id", "list_id", "import_id", "user_id")
);
