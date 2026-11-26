-- Doris twin of priv/ch/migrations/0001_overrides.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- UUID is VARCHAR(36) lowercase canonical text, enums store their names, FixedString is hex,
-- unsigned integers are widened one size. Doris needs the key columns first, in key order: a table keeps the
-- ClickHouse column order unless a comment says otherwise (Stream Load and INSERT name their columns).
-- A ClickHouse version that only adds columns or changes TTLs is `ket:noop` here: the CREATE TABLE of the table's
-- first version has its final shape, since Doris installs start at 0175 (11 §6.1, as built #196); from 0176 on a
-- version mirrors ClickHouse (ADD COLUMN is guarded by the migrator).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=from_user_id,to_user_id,from_distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_id_overrides
(
  `env_id`           VARCHAR(36) NOT NULL,
  `from_user_id`     VARCHAR(36) NOT NULL,
  `to_user_id`       VARCHAR(36),
  `from_distinct_id` STRING,
  `reason`           VARCHAR(32),
  `version`          LARGEINT,
  `squashed`         SMALLINT DEFAULT "0",
  `is_deleted`       SMALLINT DEFAULT "0",
  `created_at`       DATETIME(3)
)
UNIQUE KEY (`env_id`, `from_user_id`)
DISTRIBUTED BY HASH(`from_user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);

-- Staging for the user_id_overrides writer (11 §7.4): a Stream Load lands a batch here under its label, then one labeled
-- transaction copies it into user_id_overrides and its rollups. Day partitions expire after 2 days.
-- ket:sql_exposed: false
-- ket:dsr exempt=staging (batches live at most 2 days; subject rows are erased from user_id_overrides)
CREATE TABLE IF NOT EXISTS {database}.stage_user_id_overrides
(
  `_batch`           VARCHAR(64) NOT NULL,
  `_at`              DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`           VARCHAR(36),
  `from_user_id`     VARCHAR(36),
  `to_user_id`       VARCHAR(36),
  `from_distinct_id` STRING,
  `reason`           VARCHAR(32),
  `version`          LARGEINT,
  `squashed`         SMALLINT,
  `is_deleted`       SMALLINT,
  `created_at`       DATETIME(3)
)
DUPLICATE KEY (`_batch`, `_at`)
PARTITION BY RANGE (`_at`) ()
DISTRIBUTED BY HASH(`_batch`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-2",
  "dynamic_partition.end" = "2",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.replication_num" = "{replication}"
);

-- The canonical-id map (11 §4.1): ClickHouse reads overrides through a dictionary and the `ket_canon` UDF; Doris has
-- no SQL-bodied functions with subqueries, so the dialect joins this table (`canon` capability `:join`). One row per
-- overridden user at its latest version (an unmerged id maps to itself), written with every overrides batch.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=from_user_id,to_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_overrides_map
(
  `env_id`       VARCHAR(36) NOT NULL,
  `from_user_id` VARCHAR(36) NOT NULL,
  `to_user_id`   VARCHAR(36),
  `version`      LARGEINT
)
UNIQUE KEY (`env_id`, `from_user_id`)
DISTRIBUTED BY HASH(`from_user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "function_column.sequence_col" = "version",
  "compression" = "zstd"
);
