-- 02 §7.4 [added]: more first-touch session dimensions for the web dashboard (UTM content and term, region, city,
-- locale, host, screen size, the paid click id) and entry/exit pages over pageviews and screens only (the exit
-- page is the last `$pageview` path or `$screen` name, not the path of the last event). Sessions stored before
-- this migration have empty new columns; `Ket.Query.Web` falls back to entry_pathname / exit_url for them.
ALTER TABLE {database}.sessions {on_cluster}
  ADD COLUMN IF NOT EXISTS utm_content AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS utm_term AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS region AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS city AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS locale AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS host AggregateFunction(argMin, LowCardinality(String), DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS screen AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS click_id AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS entry_page AggregateFunction(argMin, String, DateTime64(3, 'UTC')),
  ADD COLUMN IF NOT EXISTS exit_page AggregateFunction(argMax, String, DateTime64(3, 'UTC'));

ALTER TABLE {database}.sessions_mv {on_cluster} MODIFY QUERY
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
       any(e.client_id) AS client_id, max(e.is_bot) AS is_bot, max(e.retention_days) AS retention_days,
       argMinState(e.utm_content, e.ts) AS utm_content, argMinState(e.utm_term, e.ts) AS utm_term,
       argMinState(e.region, e.ts) AS region, argMinState(e.city, e.ts) AS city,
       argMinState(e.locale, e.ts) AS locale, argMinState(e.host, e.ts) AS host,
       argMinStateIf(concat(toString(e.properties.`$screen_width`), 'x', toString(e.properties.`$screen_height`)),
                     e.ts, e.properties.`$screen_width` IS NOT NULL) AS screen,
       argMinStateIf(multiIf(e.properties.`$gclid` IS NOT NULL, 'gclid', e.properties.`$gbraid` IS NOT NULL, 'gbraid',
                             e.properties.`$wbraid` IS NOT NULL, 'wbraid', e.properties.`$msclkid` IS NOT NULL, 'msclkid',
                             e.properties.`$ttclid` IS NOT NULL, 'ttclid', e.properties.`$li_fat_id` IS NOT NULL, 'li_fat_id',
                             e.properties.`$twclid` IS NOT NULL, 'twclid', e.properties.`$fbclid` IS NOT NULL, 'fbclid', ''),
                     e.ts,
                     e.properties.`$gclid` IS NOT NULL OR e.properties.`$gbraid` IS NOT NULL
                       OR e.properties.`$wbraid` IS NOT NULL OR e.properties.`$msclkid` IS NOT NULL
                       OR e.properties.`$ttclid` IS NOT NULL OR e.properties.`$li_fat_id` IS NOT NULL
                       OR e.properties.`$twclid` IS NOT NULL OR e.properties.`$fbclid` IS NOT NULL) AS click_id,
       argMinStateIf(if(e.event = '$screen', toString(e.screen_name), e.pathname), e.ts,
                     e.event IN ('$pageview', '$screen')) AS entry_page,
       argMaxStateIf(if(e.event = '$screen', toString(e.screen_name), e.pathname), e.ts,
                     e.event IN ('$pageview', '$screen')) AS exit_page
FROM {database}.events AS e
WHERE e.session_id != toUUID('00000000-0000-0000-0000-000000000000')
GROUP BY e.env_id, e.session_id;
