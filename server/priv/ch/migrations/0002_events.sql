-- Events (02 §7.2). Block number/offset columns keep lightweight UPDATE (patch parts) a code change later (spike S8).
-- Sort key: zero-UUID sentinels, never Nullable (OD-65). user_id is not in the key so the squash can UPDATE it.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.events {on_cluster}
(
  env_id            UUID,
  ts                DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
  event             LowCardinality(String),
  uuid              UUID,
  distinct_id       String CODEC(ZSTD(1)),
  user_id           UUID,
  anonymous_id      String CODEC(ZSTD(1)),
  app_user_id       String CODEC(ZSTD(1)),
  session_id        UUID,
  device_id         UUID,
  client_id         UUID,
  os                LowCardinality(String),
  os_version        LowCardinality(String),
  browser           LowCardinality(String),
  browser_version   LowCardinality(String),
  device_type       LowCardinality(String),
  device_model      LowCardinality(String),
  device_manufacturer LowCardinality(String),
  app_version       LowCardinality(String),
  app_build         LowCardinality(String),
  lib               LowCardinality(String),
  lib_version       LowCardinality(String),
  locale            LowCardinality(String),
  timezone          LowCardinality(String),
  country_code      LowCardinality(String),
  region            LowCardinality(String),
  city              LowCardinality(String),
  url               String CODEC(ZSTD(3)),
  host              LowCardinality(String),
  pathname          String CODEC(ZSTD(3)),
  referrer          String CODEC(ZSTD(3)),
  referring_domain  LowCardinality(String),
  utm_source        LowCardinality(String),
  utm_medium        LowCardinality(String),
  utm_campaign      LowCardinality(String),
  utm_content       LowCardinality(String),
  utm_term          LowCardinality(String),
  screen_name       LowCardinality(String),
  group_0           String CODEC(ZSTD(1)),
  group_1           String CODEC(ZSTD(1)),
  group_2           String CODEC(ZSTD(1)),
  group_3           String CODEC(ZSTD(1)),
  group_4           String CODEC(ZSTD(1)),
  properties        JSON(max_dynamic_paths = 512),
  user_set          String CODEC(ZSTD(3)),
  identity_verified UInt8,
  consent           UInt16,
  is_bot            UInt8,
  ip                IPv6 DEFAULT toIPv6('::'),
  ts_offset_ms      Int32 CODEC(T64, ZSTD(1)),
  received_at       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
  retention_days    UInt16,

  INDEX idx_user        user_id      TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_session     session_id   TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_app_user    app_user_id  TYPE bloom_filter(0.01) GRANULARITY 4,
  INDEX idx_uuid        uuid         TYPE bloom_filter(0.001) GRANULARITY 4,
  INDEX idx_received    received_at  TYPE minmax GRANULARITY 1,
  INDEX idx_pathname    pathname     TYPE tokenbf_v1(8192, 3, 0) GRANULARITY 4,
  INDEX idx_conv        properties.`$ai_conversation_id`::String TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, event, toDate(ts), cityHash64(distinct_id), uuid)
SAMPLE BY cityHash64(distinct_id)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS index_granularity = 8192,
         non_replicated_deduplication_window = 1000,
         enable_block_number_column = 1,
         enable_block_offset_column = 1;

-- ket:cluster_only
-- Reads only; the batcher inserts straight into the local table on the shard chosen by the same hash.
-- ket:sql_exposed: false
-- ket:dsr exempt=distributed-view-of-events
CREATE TABLE IF NOT EXISTS {database}.events_dist {on_cluster}
AS {database}.events
ENGINE = Distributed({cluster}, {database}, events, cityHash64(env_id, distinct_id));
