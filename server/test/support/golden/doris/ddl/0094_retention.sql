CREATE TABLE IF NOT EXISTS ket.object_refs
(
  `env_id`         VARCHAR(36) NOT NULL,
  `kind`           VARCHAR(65533) NOT NULL,
  `ts`             DATETIME(3) NOT NULL,
  `key`            STRING,
  `size`           LARGEINT,
  `owner_id`       VARCHAR(36),
  `user_id`        VARCHAR(36),
  `app_user_id`    STRING,
  `anonymous_id`   STRING,
  `encrypted_kid`  STRING,
  `retention_days` INT
)
DUPLICATE KEY (`env_id`, `kind`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "compression" = "zstd"
)
