CREATE TABLE IF NOT EXISTS ket.broadcast_recipients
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
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
)
