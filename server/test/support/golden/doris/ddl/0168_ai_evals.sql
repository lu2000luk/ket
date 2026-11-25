CREATE TABLE IF NOT EXISTS ket.ai_eval_results
(
  `env_id`              VARCHAR(36) NOT NULL,
  `ts`                  DATETIME(3) NOT NULL,
  `run_id`              STRING,
  `online_eval_id`      STRING,
  `item_id`             STRING,
  `request_id`          STRING,
  `subject`             STRING,
  `subject_index`       SMALLINT,
  `evaluator_id`        STRING,
  `evaluator_kind`      STRING,
  `score`               DOUBLE NULL,
  `passed`              SMALLINT NULL,
  `reason`              STRING,
  `error`               STRING,
  `output`              STRING,
  `subject_cost_micros` BIGINT,
  `eval_cost_micros`    BIGINT,
  `latency_ms`          BIGINT
)
DUPLICATE KEY (`env_id`, `ts`)
PARTITION BY RANGE (`ts`) ()
DISTRIBUTED BY HASH(`run_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-90",
  "dynamic_partition.end" = "3",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.create_history_partition" = "true",
  "dynamic_partition.replication_num" = "1",
  "compression" = "zstd"
)
