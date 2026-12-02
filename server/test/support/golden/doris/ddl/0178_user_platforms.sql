CREATE TABLE IF NOT EXISTS ket.user_platforms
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
  "replication_num" = "1",
  "compression" = "zstd"
)
