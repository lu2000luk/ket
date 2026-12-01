-- Doris twin of priv/ch/migrations/0178_user_platforms.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- The materialized view user_platforms_mv and this version's users_mv / user_devices_mv changes (latest non-empty
-- values) are Ket.Analytics.Doris.Rollups statements in the batch transaction. A Doris database starts at the final
-- schema, so the ClickHouse backfill and repair statements have no twin here.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_platforms
(
  `env_id`          VARCHAR(36) NOT NULL,
  `user_id`         VARCHAR(36) NOT NULL,
  `os`              VARCHAR(65533) NOT NULL,
  `lib`             VARCHAR(65533) NOT NULL,
  `first_seen`      DATETIME(3) MIN,
  `last_seen`       DATETIME(3) MAX,
  `event_count`     LARGEINT SUM,
  `os_version`      AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `device_type`     AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `device_model`    AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `browser`         AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `browser_version` AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `lib_version`     AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `app_version`     AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `retention_days`  INT MAX
)
AGGREGATE KEY (`env_id`, `user_id`, `os`, `lib`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
