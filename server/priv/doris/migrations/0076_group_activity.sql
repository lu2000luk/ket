-- Doris twin of priv/ch/migrations/0076_group_activity.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- No backfill: a Doris install starts with empty events; group_activity_mv is a Ket.Analytics.Doris.Rollups statement.

-- ket:sql_exposed: false
-- ket:dsr exempt=group-data (keyed by group; the users column is a uniq sketch without raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.group_activity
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
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
