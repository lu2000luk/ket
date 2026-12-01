-- Doris twin of priv/ch/migrations/0152_policy_assignments.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.policy_assignments
(
  `env_id`        VARCHAR(36) NOT NULL,
  `policy_id`     VARCHAR(36) NOT NULL,
  `model_version` BIGINT NOT NULL,
  `ts`            DATETIME(3) NOT NULL,
  `user_id`       VARCHAR(36),
  `assignment`    MAP<STRING, STRING>,
  `margin`        FLOAT,
  `sigma`         FLOAT,
  `cluster`       INT,
  `changed`       SMALLINT,
  `since`         DATETIME(3)
)
DUPLICATE KEY (`env_id`, `policy_id`, `model_version`, `ts`)
PARTITION BY RANGE (`ts`) ()
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-180",
  "dynamic_partition.end" = "3",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.create_history_partition" = "true",
  "dynamic_partition.replication_num" = "{replication}",
  "compression" = "zstd"
);
