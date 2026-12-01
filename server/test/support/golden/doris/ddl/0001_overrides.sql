CREATE TABLE IF NOT EXISTS ket.user_id_overrides
(
  `env_id`           VARCHAR(36) NOT NULL,
  `from_user_id`     VARCHAR(36) NOT NULL,
  `to_user_id`       VARCHAR(36),
  `from_distinct_id` STRING,
  `reason`           VARCHAR(32),
  `version`          LARGEINT,
  `squashed`         SMALLINT DEFAULT "0",
  `is_deleted`       SMALLINT DEFAULT "0",
  `created_at`       DATETIME(3)
)
UNIQUE KEY (`env_id`, `from_user_id`)
DISTRIBUTED BY HASH(`from_user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
)

-- next statement
CREATE TABLE IF NOT EXISTS ket.stage_user_id_overrides
(
  `_batch`           VARCHAR(64) NOT NULL,
  `_at`              DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`           VARCHAR(36),
  `from_user_id`     VARCHAR(36),
  `to_user_id`       VARCHAR(36),
  `from_distinct_id` STRING,
  `reason`           VARCHAR(32),
  `version`          LARGEINT,
  `squashed`         SMALLINT,
  `is_deleted`       SMALLINT,
  `created_at`       DATETIME(3)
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
CREATE TABLE IF NOT EXISTS ket.user_overrides_map
(
  `env_id`       VARCHAR(36) NOT NULL,
  `from_user_id` VARCHAR(36) NOT NULL,
  `to_user_id`   VARCHAR(36),
  `version`      LARGEINT
)
UNIQUE KEY (`env_id`, `from_user_id`)
DISTRIBUTED BY HASH(`from_user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
)
