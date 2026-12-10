-- Doris twin of priv/ch/migrations/0243_imports.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- `events.source` is in the events and stage_events CREATE TABLE of 0002; events_dist has no Doris twin.
-- imported_aggregates: Unique Key (merge-on-write) on the ClickHouse sort key with version as the sequence column.

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregates per metric and dimension from other analytics tools; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.imported_aggregates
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
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
