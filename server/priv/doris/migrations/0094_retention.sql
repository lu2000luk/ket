-- Doris twin of priv/ch/migrations/0094_retention.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- The 0094 MODIFY TTLs are Ket.Analytics.Janitor deletes (per-row retention).

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete_objects_then_rows
CREATE TABLE IF NOT EXISTS {database}.object_refs
(
  `env_id`         VARCHAR(36) NOT NULL,
  `kind`           VARCHAR(65533) NOT NULL,
  `ts`             DATETIME(3) NOT NULL,
  `key`            STRING,
  `size`           LARGEINT,
  `owner_id`       VARCHAR(36),
  `user_id`        VARCHAR(36),
  `app_user_id`    STRING,
  `anonymous_id`   STRING,
  `encrypted_kid`  STRING,
  `retention_days` INT
)
DUPLICATE KEY (`env_id`, `kind`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
