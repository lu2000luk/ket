-- Doris twin of priv/ch/migrations/0174_feedback_texts.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback_texts
(
  `env_id`          VARCHAR(36) NOT NULL,
  `ts`              DATETIME(3) NOT NULL,
  `feedback_id`     VARCHAR(36) NOT NULL,
  `user_id`         VARCHAR(36),
  `app_user_id`     STRING,
  `anonymous_id`    STRING,
  `kind`            STRING,
  `rating`          SMALLINT NULL,
  `source`          STRING,
  `sentiment_value` STRING,
  `sentiment_score` FLOAT NULL,
  `message`         STRING,
  `embedding_model` STRING,
  `embedding`       ARRAY<FLOAT>,
  `version`         BIGINT,
  `retention_days`  INT
)
UNIQUE KEY (`env_id`, `ts`, `feedback_id`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`feedback_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
