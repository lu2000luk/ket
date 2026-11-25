CREATE TABLE IF NOT EXISTS ket.ai_satisfaction_estimates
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
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "ts",
  "compression" = "zstd"
)
