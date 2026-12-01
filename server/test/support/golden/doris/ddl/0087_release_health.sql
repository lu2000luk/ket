CREATE TABLE IF NOT EXISTS ket.release_sessions
(
  `env_id`         VARCHAR(36) NOT NULL,
  `release`        VARCHAR(65533) NOT NULL,
  `ts`             DATETIME(3) NOT NULL,
  `session_id`     VARCHAR(36) NOT NULL,
  `seq`            BIGINT NOT NULL,
  `client_id`      VARCHAR(36),
  `user_id`        VARCHAR(36),
  `status`         VARCHAR(32),
  `errors`         INT,
  `duration_ms`    BIGINT,
  `retention_days` INT
)
UNIQUE KEY (`env_id`, `release`, `ts`, `session_id`, `seq`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`session_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
)

-- next statement
CREATE TABLE IF NOT EXISTS ket.stage_release_sessions
(
  `_batch`         VARCHAR(64) NOT NULL,
  `_at`            DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`         VARCHAR(36),
  `release`        STRING,
  `ts`             DATETIME(3),
  `session_id`     VARCHAR(36),
  `client_id`      VARCHAR(36),
  `user_id`        VARCHAR(36),
  `status`         VARCHAR(32),
  `seq`            BIGINT,
  `errors`         INT,
  `duration_ms`    BIGINT,
  `retention_days` INT
)
DUPLICATE KEY (`_batch`, `_at`)
PARTITION BY RANGE (`_at`) ()
DISTRIBUTED BY HASH(`_batch`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-2",
  "dynamic_partition.end" = "2",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.replication_num" = "1"
)

-- next statement
CREATE TABLE IF NOT EXISTS ket.release_health_daily
(
  `env_id`         VARCHAR(36) NOT NULL,
  `release`        VARCHAR(65533) NOT NULL,
  `client_id`      VARCHAR(36) NOT NULL,
  `day`            DATE NOT NULL,
  `sessions`       HLL HLL_UNION NOT NULL,
  `errored`        HLL HLL_UNION NOT NULL,
  `abnormal`       HLL HLL_UNION NOT NULL,
  `crashed`        HLL HLL_UNION NOT NULL,
  `users`          HLL HLL_UNION NOT NULL,
  `crashed_users`  HLL HLL_UNION NOT NULL,
  `retention_days` INT MAX
)
AGGREGATE KEY (`env_id`, `release`, `client_id`, `day`)
AUTO PARTITION BY RANGE (date_trunc(`day`, 'month')) ()
DISTRIBUTED BY HASH(`client_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "compression" = "zstd"
)
