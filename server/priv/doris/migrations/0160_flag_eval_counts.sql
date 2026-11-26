-- Doris twin of priv/ch/migrations/0160_flag_eval_counts.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (per-minute counts per flag, variant and source; no user identifiers)
CREATE TABLE IF NOT EXISTS {database}.flag_eval_counts
(
  `env_id`   VARCHAR(36) NOT NULL,
  `ts`       DATETIME(3) NOT NULL,
  `flag_key` VARCHAR(65533) NOT NULL,
  `variant`  VARCHAR(65533) NOT NULL,
  `source`   VARCHAR(65533) NOT NULL,
  `evals`    LARGEINT SUM
)
AGGREGATE KEY (`env_id`, `ts`, `flag_key`, `variant`, `source`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`flag_key`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
