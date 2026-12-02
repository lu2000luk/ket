-- Doris twin of priv/ch/migrations/0004_sessions_rollups.sql (11 §4, §6.1); types per 11 §4.2, models per 11 §4.1.
-- The materialized views of this version are Ket.Analytics.Doris.Rollups statements in the batch transaction.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.sessions
(
  `env_id`            VARCHAR(36) NOT NULL,
  `session_id`        VARCHAR(36) NOT NULL,
  `user_id`           VARCHAR(36) REPLACE_IF_NOT_NULL,
  `start_ts`          DATETIME(3) MIN,
  `end_ts`            DATETIME(3) MAX,
  `event_count`       LARGEINT SUM,
  `pageview_count`    LARGEINT SUM,
  `screen_count`      LARGEINT SUM,
  `autocapture_count` LARGEINT SUM,
  `rageclick_count`   LARGEINT SUM,
  `entry_url`         AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `exit_url`          AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `entry_pathname`    AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `referring_domain`  AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `utm_source`        AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `utm_medium`        AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `utm_campaign`      AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `country_code`      AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `device_type`       AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `os`                AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `browser`           AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `app_version`       AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC,
  `client_id`         VARCHAR(36) REPLACE_IF_NOT_NULL,
  `is_bot`            SMALLINT MAX,
  `retention_days`    INT MAX,
  `utm_content`       AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `utm_term`          AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `region`            AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `city`              AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `locale`            AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `host`              AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `screen`            AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `click_id`          AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `entry_page`        AGG_STATE<min_by(string NULL, datetime(3) NULL)> GENERIC,
  `exit_page`         AGG_STATE<max_by(string NULL, datetime(3) NULL)> GENERIC
)
AGGREGATE KEY (`env_id`, `session_id`)
DISTRIBUTED BY HASH(`session_id`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketch only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.event_hourly
(
  `env_id`         VARCHAR(36) NOT NULL,
  `event`          VARCHAR(65533) NOT NULL,
  `hour`           DATETIME NOT NULL,
  `count`          LARGEINT SUM,
  `users`          HLL HLL_UNION NOT NULL,
  `retention_days` INT MAX
)
AGGREGATE KEY (`env_id`, `event`, `hour`)
AUTO PARTITION BY RANGE (date_trunc(`hour`, 'month')) ()
DISTRIBUTED BY HASH(`event`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);

-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketches only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.web_hourly
(
  `env_id`           VARCHAR(36) NOT NULL,
  `hour`             DATETIME NOT NULL,
  `host`             VARCHAR(65533) NOT NULL,
  `pathname`         VARCHAR(65533) NOT NULL,
  `referring_domain` VARCHAR(65533) NOT NULL,
  `utm_source`       VARCHAR(65533) NOT NULL,
  `utm_medium`       VARCHAR(65533) NOT NULL,
  `utm_campaign`     VARCHAR(65533) NOT NULL,
  `country_code`     VARCHAR(65533) NOT NULL,
  `device_type`      VARCHAR(65533) NOT NULL,
  `browser`          VARCHAR(65533) NOT NULL,
  `os`               VARCHAR(65533) NOT NULL,
  `pageviews`        LARGEINT SUM,
  `visitors`         HLL HLL_UNION NOT NULL,
  `sessions`         HLL HLL_UNION NOT NULL
)
AGGREGATE KEY (`env_id`, `hour`, `host`, `pathname`, `referring_domain`, `utm_source`, `utm_medium`, `utm_campaign`, `country_code`, `device_type`, `browser`, `os`)
AUTO PARTITION BY RANGE (date_trunc(`hour`, 'month')) ()
DISTRIBUTED BY HASH(`pathname`) BUCKETS AUTO
PROPERTIES (
  "replication_num" = "{replication}",
  "compression" = "zstd"
);
