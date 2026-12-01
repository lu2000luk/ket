CREATE TABLE IF NOT EXISTS ket.consent_records
(
  `env_id`         VARCHAR(36) NOT NULL,
  `ts`             DATETIME(3) NOT NULL,
  `uuid`           VARCHAR(36) NOT NULL,
  `user_id`        VARCHAR(36),
  `distinct_id`    STRING,
  `anonymous_id`   STRING,
  `app_user_id`    STRING,
  `session_id`     VARCHAR(36),
  `consent`        INT,
  `purposes`       STRING,
  `policy_version` STRING,
  `banner_version` STRING,
  `source`         STRING,
  `gpc`            SMALLINT,
  `tcf`            STRING,
  `region`         STRING,
  `mode`           STRING,
  `received_at`    DATETIME(3),
  `retention_days` INT
)
UNIQUE KEY (`env_id`, `ts`, `uuid`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
)
