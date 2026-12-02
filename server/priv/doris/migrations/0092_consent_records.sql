-- Doris twin of priv/ch/migrations/0092_consent_records.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id,anonymous_id,app_user_id mode=pseudonymize
CREATE TABLE IF NOT EXISTS {database}.consent_records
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
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);
