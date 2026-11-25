-- Doris twin of priv/ch/migrations/0003_user_store.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- The materialized views of this version are Ket.Analytics.Doris.Rollups statements in the batch transaction.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_properties
(
  `env_id`      VARCHAR(36) NOT NULL,
  `user_id`     VARCHAR(36) NOT NULL,
  `key`         VARCHAR(65533) NOT NULL,
  `value`       STRING,
  `value_type`  VARCHAR(32),
  `version`     LARGEINT,
  `is_deleted`  SMALLINT,
  `ts`          DATETIME(3),
  `source_uuid` VARCHAR(36)
)
UNIQUE KEY (`env_id`, `user_id`, `key`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.users
(
  `env_id`                   VARCHAR(36) NOT NULL,
  `user_id`                  VARCHAR(36) NOT NULL,
  `first_seen`               DATETIME(3) MIN,
  `last_seen`                DATETIME(3) MAX,
  `event_count`              LARGEINT SUM,
  `app_user_id`              AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `last_country`             AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `last_os`                  AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `last_app_version`         AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `initial_referring_domain` AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `initial_utm_source`       AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `retention_days`           INT MAX
)
AGGREGATE KEY (`env_id`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_event_counts
(
  `env_id`         VARCHAR(36) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `event`          VARCHAR(65533) NOT NULL,
  `day`            DATE NOT NULL,
  `count`          LARGEINT SUM,
  `retention_days` INT MAX
)
AGGREGATE KEY (`env_id`, `user_id`, `event`, `day`)
AUTO PARTITION BY RANGE (date_trunc(`day`, 'month')) ()
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_devices
(
  `env_id`         VARCHAR(36) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `device_id`      VARCHAR(36) NOT NULL,
  `first_seen`     DATETIME(3) MIN,
  `last_seen`      DATETIME(3) MAX,
  `event_count`    LARGEINT SUM,
  `client_id`      VARCHAR(36) REPLACE_IF_NOT_NULL,
  `os`             AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `os_version`     AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `browser`        AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `device_type`    AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `device_model`   AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `app_version`    AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `retention_days` INT MAX
)
AGGREGATE KEY (`env_id`, `user_id`, `device_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr exempt=group-data (keyed by group, not by end user)
CREATE TABLE IF NOT EXISTS {database}.group_properties
(
  `env_id`           VARCHAR(36) NOT NULL,
  `group_type_index` SMALLINT NOT NULL,
  `group_key`        VARCHAR(65533) NOT NULL,
  `key`              VARCHAR(65533) NOT NULL,
  `value`            STRING,
  `value_type`       VARCHAR(32),
  `version`          LARGEINT,
  `is_deleted`       SMALLINT,
  `ts`               DATETIME(3)
)
UNIQUE KEY (`env_id`, `group_type_index`, `group_key`, `key`)
DISTRIBUTED BY HASH(`group_key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.cohort_members
(
  `env_id`     VARCHAR(36) NOT NULL,
  `cohort_id`  VARCHAR(36) NOT NULL,
  `user_id`    VARCHAR(36) NOT NULL,
  `version`    LARGEINT,
  `is_deleted` SMALLINT
)
UNIQUE KEY (`env_id`, `cohort_id`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_kv_changes
(
  `env_id`  VARCHAR(36) NOT NULL,
  `ts`      DATETIME(3) NOT NULL,
  `user_id` VARCHAR(36),
  `key`     STRING,
  `value`   STRING,
  `version` LARGEINT,
  `actor`   STRING
)
DUPLICATE KEY (`env_id`, `ts`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
