-- Doris twin of priv/ch/migrations/0090_revenue_events.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.revenue_events
(
  `env_id`                  VARCHAR(36) NOT NULL,
  `source_id`               VARCHAR(65533) NOT NULL,
  `provider`                VARCHAR(65533) NOT NULL,
  `event_key`               VARCHAR(65533) NOT NULL,
  `kind`                    STRING,
  `ts`                      DATETIME(3),
  `user_id`                 VARCHAR(36),
  `distinct_id`             STRING,
  `customer_id`             STRING,
  `subscription_id`         STRING,
  `transaction_id`          STRING,
  `product`                 STRING,
  `plan`                    STRING,
  `interval`                STRING,
  `interval_count`          INT,
  `quantity`                BIGINT,
  `currency`                STRING,
  `amount_micros`           BIGINT,
  `reporting_currency`      STRING,
  `reporting_amount_micros` BIGINT,
  `has_mrr`                 SMALLINT,
  `mrr_micros`              BIGINT,
  `status`                  STRING,
  `is_trial`                SMALLINT,
  `period_start`            DATETIME(3),
  `period_end`              DATETIME(3),
  `country`                 STRING,
  `platform`                STRING,
  `properties`              STRING,
  `received_at`             DATETIME(3),
  `version`                 LARGEINT
)
UNIQUE KEY (`env_id`, `source_id`, `provider`, `event_key`)
DISTRIBUTED BY HASH(`event_key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
