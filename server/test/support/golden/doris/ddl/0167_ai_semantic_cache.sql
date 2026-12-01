CREATE TABLE IF NOT EXISTS ket.ai_semantic_cache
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
  "replication_num" = "1",
  "compression" = "zstd"
)
