CREATE TABLE IF NOT EXISTS ket.imported_aggregates
(
  `env_id`         VARCHAR(36) NOT NULL,
  `integration_id` VARCHAR(64) NOT NULL,
  `metric`         VARCHAR(256) NOT NULL,
  `dims`           VARCHAR(65533) NOT NULL,
  `bucket_start`   DATETIME(3) NOT NULL,
  `source`         STRING,
  `bucket_seconds` BIGINT,
  `value`          DOUBLE,
  `version`        LARGEINT
)
UNIQUE KEY (`env_id`, `integration_id`, `metric`, `dims`, `bucket_start`)
AUTO PARTITION BY RANGE (date_trunc(`bucket_start`, 'month')) ()
DISTRIBUTED BY HASH(`integration_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
)
