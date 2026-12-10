-- Doris twin of priv/ch/migrations/0235_otel.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- otel_traces_mv is a Ket.Analytics.Doris.Rollups statement in the batch transaction, so otel_spans batches go
-- through stage_otel_spans. ai_requests.span_id and crash_occurrences.trace_id are in the CREATE TABLEs of 0005.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_spans
(
  `env_id`            VARCHAR(36) NOT NULL,
  `service_name`      VARCHAR(65533) NOT NULL,
  `ts`                DATETIME(3) NOT NULL,
  `end_ts`            DATETIME(3),
  `start_ns`          LARGEINT,
  `duration_ns`       LARGEINT,
  `trace_id`          STRING,
  `span_id`           STRING,
  `parent_span_id`    STRING,
  `trace_state`       STRING,
  `flags`             BIGINT,
  `name`              STRING,
  `kind`              SMALLINT,
  `status_code`       SMALLINT,
  `status_message`    STRING,
  `scope_name`        STRING,
  `scope_version`     STRING,
  `resource_attrs`    STRING,
  `attrs`             STRING,
  `events`            STRING,
  `links`             STRING,
  `dropped`           BIGINT,
  `user_id`           VARCHAR(36),
  `distinct_id`       STRING,
  `session_id`        VARCHAR(36),
  `identity_verified` SMALLINT,
  `retention_days`    INT,
  `source`            STRING,
  `integration_id`    VARCHAR(36)
)
DUPLICATE KEY (`env_id`, `service_name`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`trace_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "bloom_filter_columns" = "trace_id, user_id",
  "compression" = "zstd"
);

-- Staging for the otel_spans writer (11 §7.4): a Stream Load lands a batch here under its label, then one labeled
-- transaction copies it into otel_spans and otel_traces. Day partitions expire after 2 days.
-- ket:sql_exposed: false
-- ket:dsr exempt=staging (batches live at most 2 days; subject rows are erased from otel_spans)
CREATE TABLE IF NOT EXISTS {database}.stage_otel_spans
(
  `_batch`            VARCHAR(64) NOT NULL,
  `_at`               DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`            VARCHAR(36),
  `service_name`      STRING,
  `ts`                DATETIME(3),
  `end_ts`            DATETIME(3),
  `start_ns`          LARGEINT,
  `duration_ns`       LARGEINT,
  `trace_id`          STRING,
  `span_id`           STRING,
  `parent_span_id`    STRING,
  `trace_state`       STRING,
  `flags`             BIGINT,
  `name`              STRING,
  `kind`              SMALLINT,
  `status_code`       SMALLINT,
  `status_message`    STRING,
  `scope_name`        STRING,
  `scope_version`     STRING,
  `resource_attrs`    STRING,
  `attrs`             STRING,
  `events`            STRING,
  `links`             STRING,
  `dropped`           BIGINT,
  `user_id`           VARCHAR(36),
  `distinct_id`       STRING,
  `session_id`        VARCHAR(36),
  `identity_verified` SMALLINT,
  `retention_days`    INT,
  `source`            STRING,
  `integration_id`    VARCHAR(36)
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

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_traces
(
  `env_id`         VARCHAR(36) NOT NULL,
  `day`            DATE NOT NULL,
  `trace_id`       VARCHAR(64) NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `start_ts`       DATETIME(3) MIN,
  `end_ts`         DATETIME(3) MAX,
  `root_service`   AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `root_name`      AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `span_count`     LARGEINT SUM,
  `error_count`    LARGEINT SUM,
  `retention_days` INT MAX,
  `source`         VARCHAR(256) MAX
)
AGGREGATE KEY (`env_id`, `day`, `trace_id`, `user_id`)
AUTO PARTITION BY RANGE (date_trunc(`day`, 'month')) ()
DISTRIBUTED BY HASH(`trace_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.otel_logs
(
  `env_id`            VARCHAR(36) NOT NULL,
  `service_name`      VARCHAR(65533) NOT NULL,
  `ts`                DATETIME(3) NOT NULL,
  `observed_ts`       DATETIME(3),
  `time_ns`           LARGEINT,
  `severity_number`   SMALLINT,
  `severity_text`     STRING,
  `body`              STRING,
  `event_name`        STRING,
  `trace_id`          STRING,
  `span_id`           STRING,
  `flags`             BIGINT,
  `scope_name`        STRING,
  `resource_attrs`    STRING,
  `attrs`             STRING,
  `dropped`           BIGINT,
  `user_id`           VARCHAR(36),
  `distinct_id`       STRING,
  `session_id`        VARCHAR(36),
  `identity_verified` SMALLINT,
  `retention_days`    INT,
  `source`            STRING,
  `integration_id`    VARCHAR(36),
  INDEX idx_body (`body`) USING INVERTED PROPERTIES ("parser" = "unicode")
)
DUPLICATE KEY (`env_id`, `service_name`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`trace_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "bloom_filter_columns" = "trace_id",
  "compression" = "zstd"
);

-- ket:sql_exposed: false
-- ket:dsr exempt=aggregate (metric points; attributes pass the env's PII policy at ingest)
CREATE TABLE IF NOT EXISTS {database}.otel_metrics
(
  `env_id`              VARCHAR(36) NOT NULL,
  `name`                VARCHAR(65533) NOT NULL,
  `series_hash`         LARGEINT NOT NULL,
  `ts`                  DATETIME(3) NOT NULL,
  `start_ts`            DATETIME(3),
  `service_name`        STRING,
  `kind`                STRING,
  `unit`                STRING,
  `temporality`         SMALLINT,
  `monotonic`           SMALLINT,
  `attrs`               MAP<STRING, STRING>,
  `resource_attrs`      STRING,
  `scope_name`          STRING,
  `value`               DOUBLE,
  `count`               LARGEINT,
  `sum`                 DOUBLE,
  `min`                 DOUBLE,
  `max`                 DOUBLE,
  `bucket_bounds`       ARRAY<DOUBLE>,
  `bucket_counts`       ARRAY<LARGEINT>,
  `exp_scale`           INT,
  `exp_zero_count`      LARGEINT,
  `exp_offset`          INT,
  `exp_negative_offset` INT,
  `exp_negative_counts` ARRAY<LARGEINT>,
  `quantiles`           ARRAY<DOUBLE>,
  `quantile_values`     ARRAY<DOUBLE>,
  `flags`               BIGINT,
  `retention_days`      INT,
  `source`              STRING,
  `integration_id`      VARCHAR(36)
)
DUPLICATE KEY (`env_id`, `name`, `series_hash`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`series_hash`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
