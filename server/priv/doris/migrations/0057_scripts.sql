-- Doris twin of priv/ch/migrations/0057_scripts.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.script_invocations
(
  `env_id`        VARCHAR(36) NOT NULL,
  `ts`            DATETIME(3) NOT NULL,
  `inv_id`        VARCHAR(36),
  `script_id`     VARCHAR(36),
  `version_id`    VARCHAR(36),
  `deployment_id` VARCHAR(36) NULL,
  `hook`          STRING,
  `hook_class`    VARCHAR(32),
  `runtime`       VARCHAR(32),
  `trigger_id`    STRING,
  `user_id`       VARCHAR(36) NULL,
  `status`        VARCHAR(32),
  `error_name`    STRING,
  `error_message` STRING,
  `error_frame`   STRING,
  `wall_us`       BIGINT,
  `queue_us`      BIGINT,
  `cpu_us`        BIGINT NULL,
  `bridge_calls`  INT,
  `bridge_us`     BIGINT,
  `effects`       INT,
  `attempt`       SMALLINT,
  `cold`          BOOLEAN,
  `node`          STRING,
  `proc`          SMALLINT,
  `log_lines`     INT,
  `ctx_ref`       STRING,
  `request_id`    STRING,
  `cache`         STRING,
  `external_ref`  STRING
)
DUPLICATE KEY (`env_id`, `ts`)
PARTITION BY RANGE (`ts`) ()
DISTRIBUTED BY HASH(`inv_id`) BUCKETS AUTO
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
-- ket:dsr exempt=no-user-column (erased by inv_id with the subject script_invocations, store ch:script_invocations, lines expire after 7 days)
CREATE TABLE IF NOT EXISTS {database}.script_logs
(
  `env_id`     VARCHAR(36) NOT NULL,
  `ts`         DATETIME(3) NOT NULL,
  `inv_id`     VARCHAR(36),
  `script_id`  VARCHAR(36),
  `version_id` VARCHAR(36),
  `seq`        INT,
  `level`      VARCHAR(32),
  `message`    STRING,
  `attrs`      STRING
)
DUPLICATE KEY (`env_id`, `ts`)
PARTITION BY RANGE (`ts`) ()
DISTRIBUTED BY HASH(`inv_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "dynamic_partition.enable" = "true",
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-7",
  "dynamic_partition.end" = "3",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.create_history_partition" = "true",
  "dynamic_partition.replication_num" = "{replication}",
  "compression" = "zstd"
);
