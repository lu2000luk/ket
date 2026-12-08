-- Doris twin of priv/ch/migrations/0422_ad_spend.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- Unique Key (merge-on-write) on the ClickHouse sort key with version as the sequence column, month partitions.

-- ket:sql_exposed: true
-- ket:dsr exempt=no-subject-data (campaign-level spend from ad platforms; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.ad_spend
(
  `env_id`                                     VARCHAR(36) NOT NULL,
  `source_id`                                  VARCHAR(36) NOT NULL,
  `date`                                       DATE NOT NULL,
  `campaign_id`                                VARCHAR(65533) NOT NULL,
  `ad_group_id`                                VARCHAR(65533) NOT NULL,
  `ad_id`                                      VARCHAR(65533) NOT NULL,
  `platform`                                   STRING,
  `account_id`                                 STRING,
  `campaign_name`                              STRING,
  `ad_group_name`                              STRING,
  `utm_source`                                 STRING,
  `utm_medium`                                 STRING,
  `utm_campaign`                               STRING,
  `utm_content`                                STRING,
  `utm_term`                                   STRING,
  `currency`                                   STRING,
  `spend_micros`                               BIGINT,
  `spend_reporting_micros`                     BIGINT,
  `impressions`                                LARGEINT,
  `clicks`                                     LARGEINT,
  `platform_conversions`                       DOUBLE,
  `platform_conversion_value_micros`           BIGINT,
  `platform_conversion_value_reporting_micros` BIGINT,
  `imported_at`                                DATETIME(3),
  `version`                                    LARGEINT
)
UNIQUE KEY (`env_id`, `source_id`, `date`, `campaign_id`, `ad_group_id`, `ad_id`)
AUTO PARTITION BY RANGE (date_trunc(`date`, 'month')) ()
DISTRIBUTED BY HASH(`source_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
