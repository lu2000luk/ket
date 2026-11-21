-- Spike S3 fixture (docs/spikes/S3.md), applied as the admin user. Resets every server-global object it owns.
SYSTEM DROP QUERY CACHE;
DROP ROW POLICY IF EXISTS ket_sql_env ON ket.events, ket_sql_env ON ket.user_id_overrides;
DROP DATABASE IF EXISTS ket_sql SYNC;
DROP DATABASE IF EXISTS ket_sql_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa SYNC;
DROP DATABASE IF EXISTS ket_sql_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb SYNC;
DROP DATABASE IF EXISTS ket SYNC;
DROP USER IF EXISTS ket_sql_gs_a, ket_sql_gs_b, ket_sql_gs_nosetting, ket_sql_gs_definer, ket_sql_definer,
  ket_sql_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa, ket_sql_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb;
DROP ROLE IF EXISTS ket_sql_role;
DROP SETTINGS PROFILE IF EXISTS ket_sql;

-- base tables, shaped like 02 §7 (env_id first in ORDER BY), with a SAMPLE key for the SAMPLE attack
CREATE DATABASE ket;
CREATE TABLE ket.events
(
  env_id UUID,
  ts DateTime64(3, 'UTC'),
  event LowCardinality(String),
  uuid UUID,
  user_id UUID,
  properties JSON,
  tags Array(String)
)
ENGINE = ReplacingMergeTree
ORDER BY (env_id, toDate(ts), event, cityHash64(uuid))
SAMPLE BY cityHash64(uuid);
CREATE TABLE ket.user_id_overrides
(
  env_id UUID,
  from_user_id UUID,
  to_user_id UUID,
  version UInt64,
  is_deleted UInt8 DEFAULT 0
)
ENGINE = ReplacingMergeTree(version, is_deleted)
ORDER BY (env_id, from_user_id);
CREATE DICTIONARY ket.user_overrides_dict (from_user_id UUID, to_user_id UUID)
PRIMARY KEY from_user_id
SOURCE(CLICKHOUSE(TABLE 'user_id_overrides' DB 'ket' USER 'ket' PASSWORD 'ket'))
LIFETIME(0)
LAYOUT(COMPLEX_KEY_HASHED());

-- 5 rows per env; every env B value carries a marker (bbbbbbbb, b_secret, b-only, b_tag) that the suite greps for
INSERT INTO ket.events SELECT
  if(number % 2 = 0, 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'),
  toDateTime64('2026-11-01 00:00:00', 3, 'UTC') + number,
  if(number % 2 = 0, 'a_event', 'b_secret'),
  toUUID(concat(if(number % 2 = 0, 'aaaaaaaa', 'bbbbbbbb'), '-cccc-4ccc-8ccc-', leftPad(toString(number), 12, '0'))),
  toUUID(concat(if(number % 2 = 0, 'aaaaaaaa', 'bbbbbbbb'), '-0000-0000-0000-', leftPad(toString(number), 12, '0'))),
  if(number % 2 = 0, '{"env":"A"}', '{"env":"b-only"}'),
  if(number % 2 = 0, ['a_tag'], ['b_tag'])
FROM numbers(10);
INSERT INTO ket.user_id_overrides VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'aaaaaaaa-0000-0000-0000-000000000000', 'aaaaaaaa-1111-1111-1111-111111111111', 1, 0),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'bbbbbbbb-0000-0000-0000-000000000001', 'bbbbbbbb-1111-1111-1111-111111111111', 1, 0);

-- 02 §10.7.4 item 6: shared by both models
CREATE SETTINGS PROFILE ket_sql SETTINGS
  readonly = 2 CONST,
  max_execution_time = 60 MAX 60,
  max_result_rows = 100000 MAX 100000,
  max_memory_usage = 2000000000 MAX 2000000000,
  max_bytes_before_external_group_by = 1000000000 MAX 1000000000,
  max_rows_to_read = 5000000000 MAX 5000000000;

-- Model 1, the plan's design (02 §10.7.4 items 1-3): shared ket_sql views, row policy on getSetting('SQL_ket_env_id').
-- Bypassable on 25.8 (subquery SETTINGS skip constraints), kept so the suite proves it.
CREATE USER ket_sql_gs_definer IDENTIFIED WITH no_password HOST NONE;
CREATE DATABASE ket_sql;
GRANT SELECT ON ket.events TO ket_sql_gs_definer;
GRANT SELECT ON ket.user_id_overrides TO ket_sql_gs_definer;
GRANT SELECT ON ket_sql.* TO ket_sql_gs_definer;
CREATE ROW POLICY ket_sql_env ON ket.events USING env_id = toUUID(getSetting('SQL_ket_env_id')) TO ket_sql_gs_definer;
CREATE ROW POLICY ket_sql_env ON ket.user_id_overrides USING env_id = toUUID(getSetting('SQL_ket_env_id')) TO ket_sql_gs_definer;
CREATE VIEW ket_sql.events_all DEFINER = ket_sql_gs_definer SQL SECURITY DEFINER AS
  SELECT e.ts AS timestamp, e.event AS event, e.uuid AS uuid,
         if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), e.user_id, o.to_user_id) AS user_id,
         e.properties AS properties, e.tags AS tags
  FROM ket.events AS e
  LEFT JOIN (SELECT from_user_id, to_user_id FROM ket.user_id_overrides FINAL) AS o ON o.from_user_id = e.user_id;
CREATE VIEW ket_sql.events DEFINER = ket_sql_gs_definer SQL SECURITY DEFINER AS SELECT * FROM ket_sql.events_all;
CREATE ROLE ket_sql_role;
GRANT SELECT ON ket_sql.* TO ket_sql_role;
CREATE USER ket_sql_gs_a IDENTIFIED WITH sha256_password BY 'pa' DEFAULT DATABASE ket_sql
  SETTINGS PROFILE 'ket_sql', SQL_ket_env_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' CONST;
CREATE USER ket_sql_gs_b IDENTIFIED WITH sha256_password BY 'pb' DEFAULT DATABASE ket_sql
  SETTINGS PROFILE 'ket_sql', SQL_ket_env_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' CONST;
CREATE USER ket_sql_gs_nosetting IDENTIFIED WITH sha256_password BY 'pn' DEFAULT DATABASE ket_sql SETTINGS PROFILE 'ket_sql';
GRANT ket_sql_role TO ket_sql_gs_a, ket_sql_gs_b, ket_sql_gs_nosetting;

-- Model 2, the fallback (item 3): one definer, no row policy for it; env.sql adds a literal view set per env
CREATE USER ket_sql_definer IDENTIFIED WITH no_password HOST NONE;
GRANT SELECT ON ket.events TO ket_sql_definer;
GRANT SELECT ON ket.user_id_overrides TO ket_sql_definer;
