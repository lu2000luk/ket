-- Doris twin of priv/ch/migrations/0167_ai_semantic_cache.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_semantic_cache
(
  `env_id`      VARCHAR(36) NOT NULL,
  `partition`   VARCHAR(65533) NOT NULL,
  `model`       STRING,
  `app_user_id` STRING,
  `embedding`   ARRAY<FLOAT>,
  `value`       STRING,
  `created_at`  DATETIME(3),
  `expires_at`  DATETIME(3)
)
DUPLICATE KEY (`env_id`, `partition`)
DISTRIBUTED BY HASH(`partition`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
