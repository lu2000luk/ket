-- Doris twin of priv/ch/migrations/0258_request_traces.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- Duplicate Key on the ClickHouse sort key, month partitions like otel_spans; rows expire per retention_days
-- through the Janitor (11 §4.4).

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.request_traces
(
  `env_id`            VARCHAR(36) NOT NULL,
  `ts`                DATETIME(3) NOT NULL,
  `request_id`        VARCHAR(36),
  `trace_id`          STRING,
  `root_span_id`      STRING,
  `client_request_id` STRING,
  `type`              STRING,
  `route`             STRING,
  `method`            STRING,
  `op`                STRING,
  `listener`          STRING,
  `status`            INT,
  `error_code`        STRING,
  `duration_us`       LARGEINT,
  `ttfb_us`           LARGEINT,
  `post_us`           LARGEINT,
  `bytes_in`          LARGEINT,
  `bytes_out`         LARGEINT,
  `ip`                STRING,
  `country`           STRING,
  `region`            STRING,
  `city`              STRING,
  `asn`               BIGINT,
  `user_agent`        STRING,
  `user_id`           VARCHAR(36),
  `distinct_id`       STRING,
  `key_id`            VARCHAR(36),
  `member_id`         VARCHAR(36),
  `ai_request_id`     VARCHAR(36),
  `model`             STRING,
  `alias`             STRING,
  `provider`          STRING,
  `ai_cache`          STRING,
  `script_ids`        ARRAY<VARCHAR(36)>,
  `invocation_ids`    ARRAY<VARCHAR(36)>,
  `cache_hits`        ARRAY<STRING>,
  `links`             ARRAY<STRING>,
  `span_count`        BIGINT,
  `error_count`       BIGINT,
  `keep_reason`       STRING,
  `partial`           SMALLINT,
  `node`              STRING,
  `ket_version`       STRING,
  `retention_days`    INT,
  `source`            STRING,
  `client_traced`     SMALLINT,
  `client_sampled`    SMALLINT,
  `edge_kind`         STRING,
  `edge_request_id`   STRING,
  `edge_region`       STRING,
  `edge_queue_us`     BIGINT,
  `replica_id`        STRING,
  `replica_region`    STRING,
  `deployment_id`     STRING
)
DUPLICATE KEY (`env_id`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`request_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "bloom_filter_columns" = "request_id, trace_id, client_request_id, user_id, edge_request_id",
  "compression" = "zstd"
);
