-- Doris twin of priv/ch/migrations/0150_behavior.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- column order: the key columns (env_id, space_id, user_id) come first, as Doris requires
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_behavior_vectors
(
  `env_id`        VARCHAR(36) NOT NULL,
  `space_id`      VARCHAR(36) NOT NULL,
  `user_id`       VARCHAR(36) NOT NULL,
  `model_version` BIGINT,
  `window_end`    DATE,
  `vec`           ARRAY<FLOAT>,
  `cluster`       INT,
  `version`       LARGEINT
)
UNIQUE KEY (`env_id`, `space_id`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
