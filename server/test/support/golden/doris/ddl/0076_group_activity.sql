CREATE TABLE IF NOT EXISTS ket.group_activity
(
  `env_id`           VARCHAR(36) NOT NULL,
  `group_type_index` SMALLINT NOT NULL,
  `group_key`        VARCHAR(65533) NOT NULL,
  `first_seen`       DATETIME(3) MIN,
  `last_seen`        DATETIME(3) MAX,
  `event_count`      LARGEINT SUM,
  `users`            HLL HLL_UNION NOT NULL
)
AGGREGATE KEY (`env_id`, `group_type_index`, `group_key`)
DISTRIBUTED BY HASH(`group_key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "compression" = "zstd"
)
