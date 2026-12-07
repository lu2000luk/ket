-- Doris twin of priv/ch/migrations/0418_broadcast_recipients.sql (11 §4, §6.1); types per 11 §4.2. Unique Key on the
-- ClickHouse sort key (ReplacingMergeTree, 11 §4.1); rows expire per retention_days through the Janitor (11 §4.4).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.broadcast_recipients
(
  `env_id`         VARCHAR(36) NOT NULL,
  `run_id`         VARCHAR(36) NOT NULL,
  `slot_at`        DATETIME(3) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `journey_id`     VARCHAR(36),
  `phase`          STRING,
  `variant`        STRING,
  `planned_at`     DATETIME(3),
  `retention_days` INT
)
UNIQUE KEY (`env_id`, `run_id`, `slot_at`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);
