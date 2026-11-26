CREATE TABLE IF NOT EXISTS ket.ai_bodies
(
  `env_id`              VARCHAR(36) NOT NULL,
  `ts`                  DATETIME(3) NOT NULL,
  `request_id`          VARCHAR(36) NOT NULL,
  `user_id`             VARCHAR(36),
  `request`             STRING,
  `response`            STRING,
  `request_ref`         STRING,
  `response_ref`        STRING,
  `response_kind`       STRING,
  `redactions`          MAP<STRING, INT>,
  `body_retention_days` INT
)
UNIQUE KEY (`env_id`, `ts`, `request_id`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`request_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
)

-- next statement
CREATE TABLE IF NOT EXISTS ket.ai_spend_daily
(
  `env_id`         VARCHAR(36) NOT NULL,
  `day`            DATE NOT NULL,
  `key_id`         VARCHAR(36) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `alias_id`       VARCHAR(36) NOT NULL,
  `provider_id`    VARCHAR(36) NOT NULL,
  `model_kind`     VARCHAR(65533) NOT NULL,
  `upstream_model` VARCHAR(65533) NOT NULL,
  `app`            VARCHAR(65533) NOT NULL,
  `requests`       LARGEINT SUM,
  `tokens`         LARGEINT SUM,
  `cost_micros`    LARGEINT SUM,
  `cache_read`     LARGEINT SUM
)
AGGREGATE KEY (`env_id`, `day`, `key_id`, `user_id`, `alias_id`, `provider_id`, `model_kind`, `upstream_model`, `app`)
AUTO PARTITION BY RANGE (date_trunc(`day`, 'month')) ()
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "compression" = "zstd"
)

-- next statement
CREATE TABLE IF NOT EXISTS ket.ai_spend_15m
(
  `env_id`         VARCHAR(36) NOT NULL,
  `bucket`         DATETIME NOT NULL,
  `key_id`         VARCHAR(36) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `alias_id`       VARCHAR(36) NOT NULL,
  `provider_id`    VARCHAR(36) NOT NULL,
  `model_kind`     VARCHAR(65533) NOT NULL,
  `upstream_model` VARCHAR(65533) NOT NULL,
  `app`            VARCHAR(65533) NOT NULL,
  `requests`       LARGEINT SUM,
  `tokens`         LARGEINT SUM,
  `cost_micros`    LARGEINT SUM,
  `cache_read`     LARGEINT SUM
)
AGGREGATE KEY (`env_id`, `bucket`, `key_id`, `user_id`, `alias_id`, `provider_id`, `model_kind`, `upstream_model`, `app`)
AUTO PARTITION BY RANGE (date_trunc(`bucket`, 'month')) ()
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "compression" = "zstd"
)
