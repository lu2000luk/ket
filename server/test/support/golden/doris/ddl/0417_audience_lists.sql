CREATE TABLE IF NOT EXISTS ket.audience_list_members
(
  `env_id`    VARCHAR(36) NOT NULL,
  `list_id`   VARCHAR(36) NOT NULL,
  `import_id` VARCHAR(36) NOT NULL,
  `user_id`   VARCHAR(36) NOT NULL,
  `id_hash`   STRING,
  `attrs`     MAP<STRING, STRING>,
  `added_at`  DATETIME(3)
)
UNIQUE KEY (`env_id`, `list_id`, `import_id`, `user_id`)
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
)
