-- User data store tables (02 §7.3, §9). Aggregating tables have no TTL on aggregated columns: Ket.Compliance retention deletes.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_properties {on_cluster}
(
  env_id      UUID,
  user_id     UUID,
  key         String,
  value       String CODEC(ZSTD(1)),
  value_type  Enum8('null'=0,'bool'=1,'int'=2,'float'=3,'string'=4,'array'=5,'object'=6,'datetime'=7),
  version     UInt64,
  is_deleted  UInt8,
  ts          DateTime64(3, 'UTC'),
  source_uuid UUID
)
ENGINE = {engine}ReplacingMergeTree(version, is_deleted)
ORDER BY (env_id, user_id, key)
SETTINGS non_replicated_deduplication_window = 1000;

-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (summary; rows are removed with the events by user_id)
CREATE TABLE IF NOT EXISTS {database}.users {on_cluster}
(
  env_id         UUID,
  user_id        UUID,
  first_seen     SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen      SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count    SimpleAggregateFunction(sum, UInt64),
  app_user_id    AggregateFunction(argMaxIf, String, DateTime64(3, 'UTC'), UInt8),
  last_country   AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  last_os        AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  last_app_version AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  initial_referring_domain AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  initial_utm_source AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
ORDER BY (env_id, user_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.users_mv {on_cluster} TO {database}.users AS
SELECT e.env_id AS env_id, e.user_id AS user_id,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count,
       argMaxIfState(e.app_user_id, e.ts, toUInt8(e.app_user_id != '')) AS app_user_id,
       argMaxState(e.country_code, e.ts) AS last_country,
       argMaxState(e.os, e.ts) AS last_os,
       argMaxState(e.app_version, e.ts) AS last_app_version,
       argMinState(e.referring_domain, e.ts) AS initial_referring_domain,
       argMinState(e.utm_source, e.ts) AS initial_utm_source,
       max(e.retention_days) AS retention_days
FROM {database}.events AS e WHERE e.is_bot = 0
GROUP BY e.env_id, e.user_id;

-- "triggered events": per user, per event, per day
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_event_counts {on_cluster}
(
  env_id UUID, user_id UUID, event LowCardinality(String), day Date,
  count UInt64, retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}SummingMergeTree(count)
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, user_id, event, day)
TTL day + toIntervalDay(retention_days);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.user_event_counts_mv {on_cluster} TO {database}.user_event_counts AS
SELECT e.env_id AS env_id, e.user_id AS user_id, e.event AS event, toDate(e.ts) AS day,
       count() AS count, max(e.retention_days) AS retention_days
FROM {database}.events AS e GROUP BY e.env_id, e.user_id, e.event, day;

-- "Devices and OSes"
-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (device summary; rows are removed with the events by user_id)
CREATE TABLE IF NOT EXISTS {database}.user_devices {on_cluster}
(
  env_id UUID, user_id UUID, device_id UUID,
  first_seen   SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen    SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count  SimpleAggregateFunction(sum, UInt64),
  client_id    SimpleAggregateFunction(any, UUID),
  os           AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  os_version   AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  browser      AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_type  AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_model AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  app_version  AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
ORDER BY (env_id, user_id, device_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.user_devices_mv {on_cluster} TO {database}.user_devices AS
SELECT e.env_id AS env_id, e.user_id AS user_id, e.device_id AS device_id,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count,
       any(e.client_id) AS client_id,
       argMaxState(e.os, e.ts) AS os,
       argMaxState(e.os_version, e.ts) AS os_version,
       argMaxState(e.browser, e.ts) AS browser,
       argMaxState(e.device_type, e.ts) AS device_type,
       argMaxState(e.device_model, e.ts) AS device_model,
       argMaxState(e.app_version, e.ts) AS app_version,
       max(e.retention_days) AS retention_days
FROM {database}.events AS e
WHERE e.device_id != toUUID('00000000-0000-0000-0000-000000000000')
GROUP BY e.env_id, e.user_id, e.device_id;

-- ket:sql_exposed: true
-- ket:dsr exempt=group-data (keyed by group, not by end user)
CREATE TABLE IF NOT EXISTS {database}.group_properties {on_cluster}
(
  env_id UUID, group_type_index UInt8, group_key String, key String,
  value String CODEC(ZSTD(1)), value_type Enum8('null'=0,'bool'=1,'int'=2,'float'=3,'string'=4,'array'=5,'object'=6,'datetime'=7),
  version UInt64, is_deleted UInt8, ts DateTime64(3, 'UTC')
)
ENGINE = {engine}ReplacingMergeTree(version, is_deleted)
ORDER BY (env_id, group_type_index, group_key, key);

-- cohort membership (materialized, 02 §10.6); canonical user ids
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.cohort_members {on_cluster}
(
  env_id UUID, cohort_id UUID, user_id UUID,
  version UInt64, is_deleted UInt8
)
ENGINE = {engine}ReplacingMergeTree(version, is_deleted)
ORDER BY (env_id, cohort_id, user_id);

-- User Store change log (02 §9.5): written by the KV flush path, makes KV values filterable and is the audit trail.
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_kv_changes {on_cluster}
(
  env_id  UUID,
  ts      DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
  user_id UUID,
  key     String,
  value   String CODEC(ZSTD(3)),
  version UInt64,
  actor   String CODEC(ZSTD(1))
)
ENGINE = {engine}ReplacingMergeTree(version)
ORDER BY (env_id, user_id, key, version)
SETTINGS non_replicated_deduplication_window = 1000;
