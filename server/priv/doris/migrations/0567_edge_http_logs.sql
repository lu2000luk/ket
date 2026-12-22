-- Doris twin of priv/ch/migrations/0567_edge_http_logs.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- Unique Key (merge-on-write) on the ClickHouse sort key (edge_request_id, so it is the first column): a log fetched
-- again replaces its row. No partitions (the key holds no time); rows expire per retention_days through the Janitor
-- (11 §4.4).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.edge_http_logs
(
  `edge_request_id`  VARCHAR(255) NOT NULL,
  `env_id`           VARCHAR(36) NOT NULL,
  `ts`               DATETIME(3),
  `edge_kind`        STRING,
  `request_id`       VARCHAR(36),
  `user_id`          VARCHAR(36),
  `service_id`       STRING,
  `deployment_id`    STRING,
  `replica_id`       STRING,
  `method`           STRING,
  `path`             STRING,
  `host`             STRING,
  `status`           INT,
  `total_ms`         FLOAT,
  `upstream_ms`      FLOAT,
  `edge_region`      STRING,
  `upstream_address` STRING,
  `upstream_proto`   STRING,
  `downstream_proto` STRING,
  `upstream_errors`  STRING,
  `response_details` STRING,
  `ip`               STRING,
  `user_agent`       STRING,
  `rx_bytes`         LARGEINT,
  `tx_bytes`         LARGEINT,
  `edge_only`        SMALLINT,
  `retention_days`   INT,
  `cache_status`     STRING,
  `security_action`  STRING,
  `worker_script`    STRING
)
UNIQUE KEY (`edge_request_id`)
DISTRIBUTED BY HASH(`edge_request_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "bloom_filter_columns" = "request_id, user_id",
  "compression" = "zstd"
);
