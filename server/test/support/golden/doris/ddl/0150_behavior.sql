CREATE TABLE IF NOT EXISTS ket.user_behavior_vectors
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
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
)
