CREATE TABLE IF NOT EXISTS ket.flag_eval_counts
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
  "replication_num" = "1",
  "compression" = "zstd"
)
