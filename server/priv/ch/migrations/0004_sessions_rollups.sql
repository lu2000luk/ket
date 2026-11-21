-- Sessions (02 §7.4) and rollups (02 §7.5). Zero-UUID session ids (none) never enter sessions (OD-65).
-- Rollups are hourly in UTC: hour/day/week/month/year windows (01 §4.9) aggregate them, minute windows read raw events.

-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.sessions {on_cluster}
(
  env_id          UUID,
  session_id      UUID,
  user_id         SimpleAggregateFunction(any, UUID),
  start_ts        SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  end_ts          SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count     SimpleAggregateFunction(sum, UInt64),
  pageview_count  SimpleAggregateFunction(sum, UInt64),
  screen_count    SimpleAggregateFunction(sum, UInt64),
  autocapture_count SimpleAggregateFunction(sum, UInt64),
  rageclick_count SimpleAggregateFunction(sum, UInt64),
  entry_url       AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  exit_url        AggregateFunction(argMax, String, DateTime64(3, 'UTC')),
  entry_pathname  AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  referring_domain AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_source      AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_medium      AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  utm_campaign    AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  country_code    AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  device_type     AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  os              AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  browser         AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  app_version     AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  client_id       SimpleAggregateFunction(any, UUID),
  is_bot          SimpleAggregateFunction(max, UInt8),
  retention_days  SimpleAggregateFunction(max, UInt16),

  -- DSR deletes by user_id (ORDER BY is session-keyed): the index lets the lightweight DELETE skip granules
  INDEX idx_user user_id TYPE bloom_filter(0.01) GRANULARITY 4
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(UUIDv7ToDateTime(session_id))
ORDER BY (env_id, toDate(UUIDv7ToDateTime(session_id)), session_id);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.sessions_mv {on_cluster} TO {database}.sessions AS
SELECT e.env_id AS env_id, e.session_id AS session_id,
       any(e.user_id) AS user_id, min(e.ts) AS start_ts, max(e.ts) AS end_ts, count() AS event_count,
       countIf(e.event = '$pageview') AS pageview_count, countIf(e.event = '$screen') AS screen_count,
       countIf(e.event = '$autocapture') AS autocapture_count, countIf(e.event = '$rageclick') AS rageclick_count,
       argMinState(e.url, e.ts) AS entry_url, argMaxState(e.url, e.ts) AS exit_url,
       argMinState(e.pathname, e.ts) AS entry_pathname,
       argMinState(e.referring_domain, e.ts) AS referring_domain, argMinState(e.utm_source, e.ts) AS utm_source,
       argMinState(e.utm_medium, e.ts) AS utm_medium, argMinState(e.utm_campaign, e.ts) AS utm_campaign,
       argMinState(e.country_code, e.ts) AS country_code, argMinState(e.device_type, e.ts) AS device_type,
       argMinState(e.os, e.ts) AS os, argMinState(e.browser, e.ts) AS browser,
       argMaxState(e.app_version, e.ts) AS app_version,
       any(e.client_id) AS client_id, max(e.is_bot) AS is_bot, max(e.retention_days) AS retention_days
FROM {database}.events AS e
WHERE e.session_id != toUUID('00000000-0000-0000-0000-000000000000')
GROUP BY e.env_id, e.session_id;

-- event list, sparklines, unfiltered trends
-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketch only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.event_hourly {on_cluster}
(
  env_id UUID, event LowCardinality(String), hour DateTime('UTC'),
  count SimpleAggregateFunction(sum, UInt64),
  users AggregateFunction(uniq, UUID),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(hour)
ORDER BY (env_id, event, hour);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.event_hourly_mv {on_cluster} TO {database}.event_hourly AS
SELECT e.env_id AS env_id, e.event AS event, toStartOfHour(e.ts, 'UTC') AS hour,
       count() AS count, uniqState(e.user_id) AS users, max(e.retention_days) AS retention_days
FROM {database}.events AS e WHERE e.is_bot = 0
GROUP BY e.env_id, e.event, hour;

-- web analytics (v1)
-- ket:sql_exposed: true
-- ket:dsr exempt=aggregate (uniq sketches only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.web_hourly {on_cluster}
(
  env_id UUID, hour DateTime('UTC'), host LowCardinality(String), pathname String,
  referring_domain LowCardinality(String), utm_source LowCardinality(String), utm_medium LowCardinality(String),
  utm_campaign LowCardinality(String), country_code LowCardinality(String), device_type LowCardinality(String),
  browser LowCardinality(String), os LowCardinality(String),
  pageviews SimpleAggregateFunction(sum, UInt64),
  visitors AggregateFunction(uniq, UUID),
  sessions AggregateFunction(uniq, UUID)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(hour)
ORDER BY (env_id, hour, host, pathname, referring_domain, utm_source, country_code, device_type);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.web_hourly_mv {on_cluster} TO {database}.web_hourly AS
SELECT e.env_id AS env_id, toStartOfHour(e.ts, 'UTC') AS hour, e.host AS host, e.pathname AS pathname,
       e.referring_domain AS referring_domain, e.utm_source AS utm_source, e.utm_medium AS utm_medium,
       e.utm_campaign AS utm_campaign, e.country_code AS country_code, e.device_type AS device_type,
       e.browser AS browser, e.os AS os,
       count() AS pageviews, uniqState(e.user_id) AS visitors, uniqStateIf(e.session_id, e.session_id != toUUID('00000000-0000-0000-0000-000000000000')) AS sessions
FROM {database}.events AS e
WHERE e.event = '$pageview' AND e.is_bot = 0
GROUP BY e.env_id, hour, e.host, e.pathname, e.referring_domain, e.utm_source, e.utm_medium, e.utm_campaign,
         e.country_code, e.device_type, e.browser, e.os;
