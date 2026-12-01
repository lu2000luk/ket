-- 02 §9 (as built, owner item 3j): the platforms of a user, per OS and SDK (`lib`), for the `os` list of users.get /
-- users.list and the user filter properties `$os_name` / `$os_type` (`Ket.Query.Platforms` normalizes the names).
-- Detail columns keep the latest non-empty value, so an event without context never blanks them.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_platforms {on_cluster}
(
  env_id UUID, user_id UUID, os LowCardinality(String), lib LowCardinality(String),
  first_seen      SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen       SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count     SimpleAggregateFunction(sum, UInt64),
  os_version      AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_type     AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  device_model    AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  browser         AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  browser_version AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  lib_version     AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  app_version     AggregateFunction(argMax, LowCardinality(String), DateTime64(3, 'UTC')),
  retention_days  SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
ORDER BY (env_id, user_id, os, lib);

-- Backfill, before the MV so nothing counts twice, and only into an empty table so a re-run is a no-op.
-- shortcut: reads this node's events only (all of them on a single node, one shard on a cluster), and events
-- inserted between this statement and the MV are missed; run per shard if a cluster ever needs it.
INSERT INTO {database}.user_platforms (env_id, user_id, os, lib, first_seen, last_seen, event_count, os_version,
  device_type, device_model, browser, browser_version, lib_version, app_version, retention_days)
SELECT e.env_id, e.user_id, e.os, e.lib, min(e.ts), max(e.ts), count(),
       argMaxStateIf(e.os_version, e.ts, e.os_version != ''),
       argMaxStateIf(e.device_type, e.ts, e.device_type != ''),
       argMaxStateIf(e.device_model, e.ts, e.device_model != ''),
       argMaxStateIf(e.browser, e.ts, e.browser != ''),
       argMaxStateIf(e.browser_version, e.ts, e.browser_version != ''),
       argMaxStateIf(e.lib_version, e.ts, e.lib_version != ''),
       argMaxStateIf(e.app_version, e.ts, e.app_version != ''),
       max(e.retention_days)
FROM {database}.events AS e
WHERE e.is_bot = 0 AND (e.os != '' OR e.lib != '') AND (SELECT count() FROM {database}.user_platforms) = 0
GROUP BY e.env_id, e.user_id, e.os, e.lib;

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.user_platforms_mv {on_cluster} TO {database}.user_platforms AS
SELECT e.env_id AS env_id, e.user_id AS user_id, e.os AS os, e.lib AS lib,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count,
       argMaxStateIf(e.os_version, e.ts, e.os_version != '') AS os_version,
       argMaxStateIf(e.device_type, e.ts, e.device_type != '') AS device_type,
       argMaxStateIf(e.device_model, e.ts, e.device_model != '') AS device_model,
       argMaxStateIf(e.browser, e.ts, e.browser != '') AS browser,
       argMaxStateIf(e.browser_version, e.ts, e.browser_version != '') AS browser_version,
       argMaxStateIf(e.lib_version, e.ts, e.lib_version != '') AS lib_version,
       argMaxStateIf(e.app_version, e.ts, e.app_version != '') AS app_version,
       max(e.retention_days) AS retention_days
FROM {database}.events AS e
WHERE e.is_bot = 0 AND (e.os != '' OR e.lib != '')
GROUP BY env_id, user_id, os, lib;

-- The user summary's country, OS and app version are the latest NON-EMPTY values: an event without them (a server
-- SDK event, a `$set`) no longer blanks what earlier events carried. Rows aggregated before keep their value.
ALTER TABLE {database}.users_mv {on_cluster} MODIFY QUERY
SELECT e.env_id AS env_id, e.user_id AS user_id,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count,
       argMaxIfState(e.app_user_id, e.ts, toUInt8(e.app_user_id != '')) AS app_user_id,
       argMaxStateIf(e.country_code, e.ts, e.country_code != '') AS last_country,
       argMaxStateIf(e.os, e.ts, e.os != '') AS last_os,
       argMaxStateIf(e.app_version, e.ts, e.app_version != '') AS last_app_version,
       argMinState(e.referring_domain, e.ts) AS initial_referring_domain,
       argMinState(e.utm_source, e.ts) AS initial_utm_source,
       max(e.retention_days) AS retention_days
FROM {database}.events AS e WHERE e.is_bot = 0
GROUP BY e.env_id, e.user_id;

ALTER TABLE {database}.user_devices_mv {on_cluster} MODIFY QUERY
SELECT e.env_id AS env_id, e.user_id AS user_id, e.device_id AS device_id,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count,
       any(e.client_id) AS client_id,
       argMaxStateIf(e.os, e.ts, e.os != '') AS os,
       argMaxStateIf(e.os_version, e.ts, e.os_version != '') AS os_version,
       argMaxStateIf(e.browser, e.ts, e.browser != '') AS browser,
       argMaxStateIf(e.device_type, e.ts, e.device_type != '') AS device_type,
       argMaxStateIf(e.device_model, e.ts, e.device_model != '') AS device_model,
       argMaxStateIf(e.app_version, e.ts, e.app_version != '') AS app_version,
       max(e.retention_days) AS retention_days
FROM {database}.events AS e
WHERE e.device_id != toUUID('00000000-0000-0000-0000-000000000000')
GROUP BY e.env_id, e.user_id, e.device_id;
