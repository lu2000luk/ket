-- Doris twin of priv/ch/migrations/0081_ai_satisfaction.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- column order: the key columns (env_id, message_id) come first, as Doris requires
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_satisfaction_estimates
(
  `env_id`           VARCHAR(36) NOT NULL,
  `message_id`       VARCHAR(65533) NOT NULL,
  `project_id`       VARCHAR(36),
  `ts`               DATETIME(3),
  `conversation_id`  STRING,
  `user_id`          VARCHAR(36),
  `alias_id`         VARCHAR(36),
  `upstream_model`   STRING,
  `msg_ts`           DATETIME(3),
  `stage`            STRING,
  `model_version`    STRING,
  `score`            FLOAT,
  `predicted_rating` SMALLINT,
  `predicted_value`  STRING,
  `confidence`       FLOAT,
  `top_factors`      MAP<STRING, FLOAT>,
  `features`         MAP<STRING, FLOAT>,
  `explicit_rating`  SMALLINT NULL,
  `label`            FLOAT NULL,
  `label_weight`     FLOAT,
  `judge`            SMALLINT,
  `updates`          SMALLINT,
  `retention_days`   INT
)
UNIQUE KEY (`env_id`, `message_id`)
DISTRIBUTED BY HASH(`message_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "ts",
  "compression" = "zstd"
);
