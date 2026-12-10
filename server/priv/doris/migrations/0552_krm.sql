-- Doris twin of priv/ch/migrations/0552_krm.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- Unique Key (merge-on-write) on the ClickHouse sort keys: a re-written sample replaces its row, rollups replace by
-- version and series by last_seen (sequence columns). Rows expire by retention_h through the Janitor (11 §4.4).
-- otel_logs.source is in the otel_logs CREATE TABLE of 0235; the ALTER at the end adds it to a database created
-- before (the migrator skips a column information_schema already lists).

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_samples
(
  `env_id`      VARCHAR(36) NOT NULL,
  `monitor_id`  VARCHAR(36) NOT NULL,
  `metric`      VARCHAR(65533) NOT NULL,
  `series_hash` LARGEINT NOT NULL,
  `ts`          DATETIME(3) NOT NULL,
  `labels`      MAP<STRING, STRING>,
  `kind`        STRING,
  `value`       DOUBLE,
  `v_min`       DOUBLE NULL,
  `v_max`       DOUBLE NULL,
  `v_p95`       DOUBLE NULL,
  `v_count`     BIGINT,
  `retention_h` BIGINT
)
UNIQUE KEY (`env_id`, `monitor_id`, `metric`, `series_hash`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'day')) ()
DISTRIBUTED BY HASH(`monitor_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_rollups
(
  `env_id`      VARCHAR(36) NOT NULL,
  `monitor_id`  VARCHAR(36) NOT NULL,
  `res`         BIGINT NOT NULL,
  `metric`      VARCHAR(65533) NOT NULL,
  `series_hash` LARGEINT NOT NULL,
  `ts`          DATETIME(3) NOT NULL,
  `labels`      MAP<STRING, STRING>,
  `kind`        STRING,
  `v_min`       DOUBLE,
  `v_max`       DOUBLE,
  `v_sum`       DOUBLE,
  `v_count`     LARGEINT,
  `v_first`     DOUBLE,
  `v_last`      DOUBLE,
  `v_p95`       DOUBLE,
  `approx`      SMALLINT,
  `hist`        ARRAY<BIGINT>,
  `hist_offset` INT,
  `retention_h` BIGINT,
  `version`     LARGEINT
)
UNIQUE KEY (`env_id`, `monitor_id`, `res`, `metric`, `series_hash`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`monitor_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr exempt=no_subject (machine metrics: no end-user data)
CREATE TABLE IF NOT EXISTS {database}.krm_series
(
  `env_id`      VARCHAR(36) NOT NULL,
  `metric`      VARCHAR(65533) NOT NULL,
  `series_hash` LARGEINT NOT NULL,
  `monitor_id`  VARCHAR(36),
  `labels`      MAP<STRING, STRING>,
  `kind`        STRING,
  `unit`        STRING,
  `first_seen`  DATETIME(3),
  `last_seen`   DATETIME(3),
  `retention_h` BIGINT
)
UNIQUE KEY (`env_id`, `metric`, `series_hash`)
DISTRIBUTED BY HASH(`series_hash`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "last_seen",
  "compression" = "zstd"
);

ALTER TABLE {database}.otel_logs ADD COLUMN `source` STRING;
