-- Doris twin of priv/ch/migrations/0005_subsystems.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.crash_occurrences
(
  `env_id`            VARCHAR(36) NOT NULL,
  `ts`                DATETIME(3) NOT NULL,
  `uuid`              VARCHAR(36) NOT NULL,
  `issue_id`          VARCHAR(36),
  `fingerprint`       VARCHAR(32),
  `user_id`           VARCHAR(36),
  `distinct_id`       STRING,
  `session_id`        VARCHAR(36),
  `device_id`         VARCHAR(36),
  `client_id`         VARCHAR(36),
  `release`           STRING,
  `platform`          STRING,
  `level`             STRING,
  `priority`          SMALLINT,
  `handled`           SMALLINT,
  `exception_type`    STRING,
  `message`           STRING,
  `frames`            STRING,
  `os`                STRING,
  `os_version`        STRING,
  `device_model`      STRING,
  `app_version`       STRING,
  `country_code`      STRING,
  `dump_key`          STRING,
  `symbolicated`      SMALLINT,
  `properties`        VARIANT,
  `received_at`       DATETIME(3),
  `retention_days`    INT,
  `payload`           STRING,
  `identity_verified` SMALLINT,
  `trace_id`          STRING
)
UNIQUE KEY (`env_id`, `ts`, `uuid`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.feedback
(
  `env_id`             VARCHAR(36) NOT NULL,
  `ts`                 DATETIME(3) NOT NULL,
  `uuid`               VARCHAR(36) NOT NULL,
  `user_id`            VARCHAR(36),
  `distinct_id`        STRING,
  `session_id`         VARCHAR(36),
  `client_id`          VARCHAR(36),
  `source`             STRING,
  `survey_id`          VARCHAR(36),
  `question_id`        STRING,
  `rating`             SMALLINT,
  `rating_scale`       SMALLINT,
  `sentiment_value`    STRING,
  `sentiment_score`    FLOAT NULL,
  `text`               STRING,
  `tags`               ARRAY<STRING>,
  `ai_conversation_id` STRING,
  `ai_message_id`      STRING,
  `estimated`          SMALLINT,
  `confidence`         FLOAT,
  `attachment_keys`    ARRAY<STRING>,
  `properties`         VARIANT,
  `received_at`        DATETIME(3),
  `retention_days`     INT
)
UNIQUE KEY (`env_id`, `ts`, `uuid`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_requests
(
  `env_id`                 VARCHAR(36) NOT NULL,
  `ts`                     DATETIME(3) NOT NULL,
  `uuid`                   VARCHAR(36) NOT NULL,
  `conversation_id`        STRING,
  `message_id`             STRING,
  `user_id`                VARCHAR(36),
  `app_user_id`            STRING,
  `client_id`              VARCHAR(36),
  `virtual_key_id`         VARCHAR(36),
  `provider`               STRING,
  `provider_connection_id` VARCHAR(36),
  `requested_model`        STRING,
  `model_alias`            STRING,
  `resolved_model`         STRING,
  `route_reason`           STRING,
  `status`                 STRING,
  `http_status`            INT,
  `error_code`             STRING,
  `stream`                 SMALLINT,
  `input_tokens`           BIGINT,
  `output_tokens`          BIGINT,
  `cache_read_tokens`      BIGINT,
  `cache_write_tokens`     BIGINT,
  `reasoning_tokens`       BIGINT,
  `cost_micros`            BIGINT,
  `latency_ms`             BIGINT,
  `ttft_ms`                BIGINT,
  `upstream_ms`            BIGINT,
  `cache`                  VARCHAR(32),
  `prompt_hash`            VARCHAR(32),
  `body_key`               STRING,
  `properties`             VARIANT,
  `received_at`            DATETIME(3),
  `retention_days`         INT,
  `key_id`                 VARCHAR(36),
  `key_kind`               STRING,
  `alias_id`               VARCHAR(36),
  `origin`                 VARCHAR(65533) DEFAULT "app",
  `purpose`                STRING,
  `api_type`               STRING,
  `model_kind`             VARCHAR(65533) DEFAULT "chat",
  `ingress_format`         STRING,
  `egress_format`          STRING,
  `translated`             SMALLINT,
  `attempts`               SMALLINT,
  `abort_action`           STRING,
  `finish_reason`          STRING,
  `ket_overhead_us`        BIGINT,
  `tokens_cache_write_5m`  BIGINT,
  `tokens_cache_write_1h`  BIGINT,
  `usage_estimated`        SMALLINT,
  `upstream_cost_micros`   LARGEINT NULL,
  `client`                 STRING,
  `trace_id`               STRING,
  `log_level`              STRING,
  `log_level_source`       STRING,
  `units_images`           BIGINT,
  `units_audio_s_in`       FLOAT,
  `units_audio_s_out`      FLOAT,
  `units_video_s`          FLOAT,
  `units_chars`            BIGINT,
  `units_search`           BIGINT,
  `media_bytes_out`        LARGEINT,
  `app`                    STRING,
  `insured`                SMALLINT,
  `provider_cost_micros`   BIGINT,
  `error_message`          STRING,
  `conv_source`            STRING,
  `cache_savings_micros`   BIGINT,
  `span_id`                STRING,
  `script_version`         VARCHAR(36),
  `invocation_id`          VARCHAR(36)
)
UNIQUE KEY (`env_id`, `ts`, `uuid`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);

-- Staging for the ai_requests writer (11 §7.4): a Stream Load lands a batch here under its label, then one labeled
-- transaction copies it into ai_requests and its rollups. Day partitions expire after 2 days.
-- ket:sql_exposed: false
-- ket:dsr exempt=staging (batches live at most 2 days; subject rows are erased from ai_requests)
CREATE TABLE IF NOT EXISTS {database}.stage_ai_requests
(
  `_batch`                 VARCHAR(64) NOT NULL,
  `_at`                    DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`                 VARCHAR(36),
  `ts`                     DATETIME(3),
  `uuid`                   VARCHAR(36),
  `conversation_id`        STRING,
  `message_id`             STRING,
  `user_id`                VARCHAR(36),
  `app_user_id`            STRING,
  `client_id`              VARCHAR(36),
  `virtual_key_id`         VARCHAR(36),
  `provider`               STRING,
  `provider_connection_id` VARCHAR(36),
  `requested_model`        STRING,
  `model_alias`            STRING,
  `resolved_model`         STRING,
  `route_reason`           STRING,
  `status`                 STRING,
  `http_status`            INT,
  `error_code`             STRING,
  `stream`                 SMALLINT,
  `input_tokens`           BIGINT,
  `output_tokens`          BIGINT,
  `cache_read_tokens`      BIGINT,
  `cache_write_tokens`     BIGINT,
  `reasoning_tokens`       BIGINT,
  `cost_micros`            BIGINT,
  `latency_ms`             BIGINT,
  `ttft_ms`                BIGINT,
  `upstream_ms`            BIGINT,
  `cache`                  VARCHAR(32),
  `prompt_hash`            VARCHAR(32),
  `body_key`               STRING,
  `properties`             VARIANT,
  `received_at`            DATETIME(3),
  `retention_days`         INT,
  `key_id`                 VARCHAR(36),
  `key_kind`               STRING,
  `alias_id`               VARCHAR(36),
  `origin`                 STRING,
  `purpose`                STRING,
  `api_type`               STRING,
  `model_kind`             STRING,
  `ingress_format`         STRING,
  `egress_format`          STRING,
  `translated`             SMALLINT,
  `attempts`               SMALLINT,
  `abort_action`           STRING,
  `finish_reason`          STRING,
  `ket_overhead_us`        BIGINT,
  `tokens_cache_write_5m`  BIGINT,
  `tokens_cache_write_1h`  BIGINT,
  `usage_estimated`        SMALLINT,
  `upstream_cost_micros`   LARGEINT NULL,
  `client`                 STRING,
  `trace_id`               STRING,
  `log_level`              STRING,
  `log_level_source`       STRING,
  `units_images`           BIGINT,
  `units_audio_s_in`       FLOAT,
  `units_audio_s_out`      FLOAT,
  `units_video_s`          FLOAT,
  `units_chars`            BIGINT,
  `units_search`           BIGINT,
  `media_bytes_out`        LARGEINT,
  `app`                    STRING,
  `insured`                SMALLINT,
  `provider_cost_micros`   BIGINT,
  `error_message`          STRING,
  `conv_source`            STRING,
  `cache_savings_micros`   BIGINT,
  `span_id`                STRING,
  `script_version`         VARCHAR(36),
  `invocation_id`          VARCHAR(36)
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

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.flag_exposures
(
  `env_id`         VARCHAR(36) NOT NULL,
  `flag_key`       VARCHAR(65533) NOT NULL,
  `day`            DATE NOT NULL,
  `user_id`        VARCHAR(36) NOT NULL,
  `variant`        VARCHAR(65533) NOT NULL,
  `flag_id`        VARCHAR(36) REPLACE_IF_NOT_NULL,
  `experiment_id`  VARCHAR(36) MAX,
  `first_ts`       DATETIME(3) MIN,
  `last_ts`        DATETIME(3) MAX,
  `exposures`      LARGEINT SUM,
  `distinct_id`    STRING REPLACE_IF_NOT_NULL,
  `rule_id`        STRING REPLACE_IF_NOT_NULL,
  `flag_version`   BIGINT MAX,
  `client_id`      VARCHAR(36) REPLACE_IF_NOT_NULL,
  `retention_days` INT MAX,
  `reason`         STRING REPLACE_IF_NOT_NULL,
  `reason_detail`  STRING REPLACE_IF_NOT_NULL,
  `policy_model`   BIGINT MAX
)
AGGREGATE KEY (`env_id`, `flag_key`, `day`, `user_id`, `variant`)
AUTO PARTITION BY RANGE (date_trunc(`day`, 'month')) ()
DISTRIBUTED BY HASH(`user_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: false
-- ket:dsr exempt=no-subject-data (aggregated warnings; samples hold no identifiers)
CREATE TABLE IF NOT EXISTS {database}.ingest_warnings
(
  `env_id` VARCHAR(36) NOT NULL,
  `ts`     DATETIME(3) NOT NULL,
  `code`   STRING,
  `event`  STRING,
  `count`  BIGINT,
  `sample` STRING,
  `lib`    STRING
)
DUPLICATE KEY (`env_id`, `ts`)
PARTITION BY RANGE (`ts`) ()
DISTRIBUTED BY HASH(`env_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-30",
  "dynamic_partition.end" = "3",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.create_history_partition" = "true",
  "dynamic_partition.replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.heatmap_points
(
  `env_id`          VARCHAR(36) NOT NULL,
  `ts`              DATETIME(3) NOT NULL,
  `uuid`            VARCHAR(36),
  `user_id`         VARCHAR(36),
  `session_id`      VARCHAR(36),
  `host`            STRING,
  `pathname`        STRING,
  `viewport_bucket` INT,
  `type`            VARCHAR(32),
  `x`               INT,
  `y`               BIGINT,
  `retention_days`  INT
)
DUPLICATE KEY (`env_id`, `ts`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
