-- Doris twin of priv/ch/migrations/0002_events.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- events_dist (cluster only) has no Doris twin: Doris distributes tablets natively.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.events
(
  `env_id`              VARCHAR(36) NOT NULL,
  `ts`                  DATETIME(3) NOT NULL,
  `event`               VARCHAR(65533) NOT NULL,
  `uuid`                VARCHAR(36) NOT NULL,
  `distinct_id`         STRING,
  `user_id`             VARCHAR(36),
  `anonymous_id`        STRING,
  `app_user_id`         STRING,
  `session_id`          VARCHAR(36),
  `device_id`           VARCHAR(36),
  `client_id`           VARCHAR(36),
  `os`                  STRING,
  `os_version`          STRING,
  `browser`             STRING,
  `browser_version`     STRING,
  `device_type`         STRING,
  `device_model`        STRING,
  `device_manufacturer` STRING,
  `app_version`         STRING,
  `app_build`           STRING,
  `app_namespace`       STRING,
  `lib`                 STRING,
  `lib_version`         STRING,
  `locale`              STRING,
  `timezone`            STRING,
  `country_code`        STRING,
  `region`              STRING,
  `city`                STRING,
  `url`                 STRING,
  `host`                STRING,
  `pathname`            STRING,
  `referrer`            STRING,
  `referring_domain`    STRING,
  `utm_source`          STRING,
  `utm_medium`          STRING,
  `utm_campaign`        STRING,
  `utm_content`         STRING,
  `utm_term`            STRING,
  `screen_name`         STRING,
  `group_0`             STRING,
  `group_1`             STRING,
  `group_2`             STRING,
  `group_3`             STRING,
  `group_4`             STRING,
  `properties`          VARIANT,
  `user_set`            STRING,
  `identity_verified`   SMALLINT,
  `consent`             INT,
  `is_bot`              SMALLINT,
  `ip`                  IPV6,
  `ts_offset_ms`        INT,
  `received_at`         DATETIME(3),
  `retention_days`      INT,
  `source`              STRING
)
UNIQUE KEY (`env_id`, `ts`, `event`, `uuid`)
AUTO PARTITION BY RANGE (date_trunc(`ts`, 'month')) ()
DISTRIBUTED BY HASH(`uuid`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "enable_unique_key_merge_on_write" = "true",
  "compression" = "zstd"
);

-- Staging for the events writer (11 §7.4): a Stream Load lands a batch here under its label, then one labeled
-- transaction copies it into events and its rollups. Day partitions expire after 2 days.
-- ket:sql_exposed: false
-- ket:dsr exempt=staging (batches live at most 2 days; subject rows are erased from events)
CREATE TABLE IF NOT EXISTS {database}.stage_events
(
  `_batch`              VARCHAR(64) NOT NULL,
  `_at`                 DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `env_id`              VARCHAR(36),
  `ts`                  DATETIME(3),
  `event`               STRING,
  `uuid`                VARCHAR(36),
  `distinct_id`         STRING,
  `user_id`             VARCHAR(36),
  `anonymous_id`        STRING,
  `app_user_id`         STRING,
  `session_id`          VARCHAR(36),
  `device_id`           VARCHAR(36),
  `client_id`           VARCHAR(36),
  `os`                  STRING,
  `os_version`          STRING,
  `browser`             STRING,
  `browser_version`     STRING,
  `device_type`         STRING,
  `device_model`        STRING,
  `device_manufacturer` STRING,
  `app_version`         STRING,
  `app_build`           STRING,
  `app_namespace`       STRING,
  `lib`                 STRING,
  `lib_version`         STRING,
  `locale`              STRING,
  `timezone`            STRING,
  `country_code`        STRING,
  `region`              STRING,
  `city`                STRING,
  `url`                 STRING,
  `host`                STRING,
  `pathname`            STRING,
  `referrer`            STRING,
  `referring_domain`    STRING,
  `utm_source`          STRING,
  `utm_medium`          STRING,
  `utm_campaign`        STRING,
  `utm_content`         STRING,
  `utm_term`            STRING,
  `screen_name`         STRING,
  `group_0`             STRING,
  `group_1`             STRING,
  `group_2`             STRING,
  `group_3`             STRING,
  `group_4`             STRING,
  `properties`          VARIANT,
  `user_set`            STRING,
  `identity_verified`   SMALLINT,
  `consent`             INT,
  `is_bot`              SMALLINT,
  `ip`                  IPV6,
  `ts_offset_ms`        INT,
  `received_at`         DATETIME(3),
  `retention_days`      INT,
  `source`              STRING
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
