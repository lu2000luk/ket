-- Doris twin of priv/ch/migrations/0417_audience_lists.sql (11 §4, §6.1); types per 11 §4.2. Unique Key on the
-- ClickHouse sort key (ReplacingMergeTree, 11 §4.1).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.audience_list_members
(
  `env_id`    VARCHAR(36) NOT NULL,
  `list_id`   VARCHAR(36) NOT NULL,
  `import_id` VARCHAR(36) NOT NULL,
  `user_id`   VARCHAR(36) NOT NULL,
  `id_hash`   STRING,
  `attrs`     MAP<STRING, STRING>,
  `added_at`  DATETIME(3)
)
UNIQUE KEY (`env_id`, `list_id`, `import_id`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);
