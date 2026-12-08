CREATE TABLE IF NOT EXISTS ket.deliveries
(
  `env_id`              VARCHAR(36) NOT NULL,
  `ts`                  DATETIME(3) NOT NULL,
  `delivery_id`         VARCHAR(36),
  `user_id`             VARCHAR(36),
  `channel`             STRING,
  `provider`            STRING,
  `connection_id`       VARCHAR(36),
  `template_id`         VARCHAR(36),
  `template_version`    BIGINT,
  `journey_id`          VARCHAR(36),
  `journey_version`     BIGINT,
  `node_id`             STRING,
  `topic`               STRING,
  `category`            STRING,
  `source`              STRING,
  `status`              STRING,
  `reason`              STRING,
  `provider_message_id` STRING,
  `cost_micros`         BIGINT,
  `retention_days`      INT,
  `run_id`              VARCHAR(36),
  `variant`             STRING,
  `link_index`          INT,
  `machine_open`        BOOLEAN
)
DUPLICATE KEY (`env_id`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`delivery_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "1",
  "bloom_filter_columns" = "delivery_id, user_id, run_id",
  "compression" = "zstd"
)
