-- Identity overrides (02 §7.1, §8). Dictionary design follows spike S-I1 (docs/spikes/S-I1-S-I3.md):
-- the dictionary reads the latest-version view, not the table.
-- Overrides and the dictionary assume a single shard (multi-shard is later).
-- Dictionary credentials are baked into the dictionary DDL: after changing the ClickHouse password, DROP DICTIONARY
-- <db>.user_overrides_dict, DELETE FROM <db>.schema_migrations WHERE version = 1, then migrate again (all statements are idempotent).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=from_user_id,to_user_id,from_distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_id_overrides {on_cluster}
(
  env_id           UUID,
  from_user_id     UUID,
  to_user_id       UUID,
  from_distinct_id String CODEC(ZSTD(1)),
  reason           Enum8('identify' = 1, 'alias' = 2, 'merge' = 3, 'chain_flatten' = 4),
  version          UInt64,
  squashed         UInt8 DEFAULT 0,
  is_deleted       UInt8 DEFAULT 0,
  created_at       DateTime64(3, 'UTC'),

  INDEX idx_to to_user_id TYPE bloom_filter(0.01) GRANULARITY 1
)
ENGINE = {engine}ReplacingMergeTree(version, is_deleted)
ORDER BY (env_id, from_user_id)
SETTINGS non_replicated_deduplication_window = 1000;

-- One row per key at its latest version; an unmerged id maps to itself. created_at is the incremental-refresh field.
CREATE VIEW IF NOT EXISTS {database}.user_id_overrides_latest {on_cluster} AS
SELECT env_id, from_user_id,
  argMax(if(is_deleted = 1, from_user_id, to_user_id), version) AS to_user_id,
  max(created_at) AS created_at
FROM {database}.user_id_overrides
GROUP BY env_id, from_user_id;

CREATE DICTIONARY IF NOT EXISTS {database}.user_overrides_dict {on_cluster}
(
  from_user_id UUID,
  to_user_id   UUID
)
PRIMARY KEY from_user_id
SOURCE(CLICKHOUSE(
  TABLE 'user_id_overrides_latest' DB '{database}' USER '{dict_user}' PASSWORD '{dict_password}'
  WHERE 'created_at > now() - INTERVAL 90 DAY'
  UPDATE_FIELD 'created_at' UPDATE_LAG 15))
LIFETIME(MIN 20 MAX 40)
LAYOUT(COMPLEX_KEY_HASHED());

-- Canonical id helper. Functions are server-global, so REPLACE keeps it pointing at the latest migrated database:
-- one Ket install per ClickHouse server, or set the `:canon_fn` migrator option (default `ket_canon`) per database.
CREATE OR REPLACE FUNCTION {canon_fn} {on_cluster} AS (u) ->
  dictGetOrDefault('{database}.user_overrides_dict', 'to_user_id', tuple(u), u);
