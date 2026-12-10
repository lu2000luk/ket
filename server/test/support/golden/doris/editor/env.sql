CREATE TABLE IF NOT EXISTS ket.ket_editor_envs (env_hex VARCHAR(32) NOT NULL, version VARCHAR(32))
UNIQUE KEY (env_hex) DISTRIBUTED BY HASH(env_hex) BUCKETS 1
PROPERTIES ("replication_num" = "1", "enable_unique_key_merge_on_write" = "true");

CREATE WORKLOAD GROUP IF NOT EXISTS ket_sql
PROPERTIES ("cpu_share" = "256", "memory_limit" = "20%", "enable_memory_overcommit" = "false",
            "max_concurrency" = "8", "max_queue_size" = "32", "queue_timeout" = "10000");

CREATE WORKLOAD GROUP IF NOT EXISTS ket_sql_export
PROPERTIES ("cpu_share" = "128", "memory_limit" = "20%", "enable_memory_overcommit" = "false",
            "max_concurrency" = "2", "max_queue_size" = "8", "queue_timeout" = "60000");

CREATE DATABASE IF NOT EXISTS ket_sql_000000000000000000000000000000e1;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.user_id_overrides AS
SELECT o.from_user_id AS from_user_id, o.to_user_id AS to_user_id
FROM ket.user_overrides_map AS o
WHERE o.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.events_all AS
SELECT e.uuid AS uuid, e.event AS event, e.ts AS `timestamp`,
  coalesce(o.to_user_id, e.user_id) AS user_id,
  e.distinct_id AS distinct_id, e.anonymous_id AS anonymous_id, e.app_user_id AS app_user_id,
  e.session_id AS session_id, e.device_id AS device_id, e.client_id AS client_id,
  e.os AS os, e.os_version AS os_version, e.browser AS browser,
  e.browser_version AS browser_version, e.device_type AS device_type,
  e.device_model AS device_model, e.device_manufacturer AS device_manufacturer,
  e.app_version AS app_version, e.app_build AS app_build,
  e.app_namespace AS app_namespace,
  e.lib AS lib, e.lib_version AS lib_version, e.locale AS locale,
  e.timezone AS timezone, e.country_code AS country_code,
  e.region AS region, e.city AS city, e.url AS url, e.host AS host,
  e.pathname AS pathname, e.referrer AS referrer, e.referring_domain AS referring_domain,
  e.utm_source AS utm_source, e.utm_medium AS utm_medium,
  e.utm_campaign AS utm_campaign, e.utm_content AS utm_content,
  e.utm_term AS utm_term, e.screen_name AS screen_name,
  e.group_0 AS group_0, e.group_1 AS group_1, e.group_2 AS group_2, e.group_3 AS group_3, e.group_4 AS group_4,
  e.properties AS properties, e.identity_verified AS identity_verified, e.consent AS consent, e.is_bot AS is_bot,
  e.received_at AS received_at, e.source AS source
FROM ket.events AS e
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = e.user_id
WHERE e.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.events AS
SELECT * FROM ket_sql_000000000000000000000000000000e1.events_all WHERE is_bot = 0;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.users AS
SELECT coalesce(o.to_user_id, u.user_id) AS user_id,
  min(u.first_seen) AS first_seen, max(u.last_seen) AS last_seen, sum(u.event_count) AS event_count,
  max_by_merge(u.app_user_id) AS app_user_id, max_by_merge(u.last_country) AS last_country,
  max_by_merge(u.last_os) AS last_os,
  max_by_merge(u.last_app_version) AS last_app_version,
  min_by_merge(u.initial_referring_domain) AS initial_referring_domain,
  min_by_merge(u.initial_utm_source) AS initial_utm_source
FROM ket.users AS u
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = u.user_id
WHERE u.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY coalesce(o.to_user_id, u.user_id);

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.user_properties_latest AS
SELECT coalesce(o.to_user_id, p.user_id) AS user_id,
  p.`key` AS `key`, max_by(p.value, p.version) AS value,
  max_by(p.value_type, p.version) AS value_type, max(p.ts) AS updated_at
FROM (SELECT * FROM ket.user_properties WHERE is_deleted = 0) AS p
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = p.user_id
WHERE p.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY coalesce(o.to_user_id, p.user_id), `key`;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.user_kv_latest AS
SELECT coalesce(o.to_user_id, k.user_id) AS user_id,
  k.`key` AS `key`, max_by(k.value, k.version) AS value, max(k.ts) AS updated_at
FROM ket.user_kv_changes AS k
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = k.user_id
WHERE k.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY coalesce(o.to_user_id, k.user_id), `key`;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.sessions AS
SELECT s.session_id AS session_id,
  coalesce(o.to_user_id, s.raw_user_id) AS user_id,
  s.start_timestamp AS start_timestamp, s.end_timestamp AS end_timestamp,
  timestampdiff(SECOND, s.start_timestamp, s.end_timestamp) AS duration,
  timestampdiff(MILLISECOND, s.start_timestamp, s.end_timestamp) AS duration_ms,
  cast(s.pageview_count + s.screen_count <= 1
    AND timestampdiff(MILLISECOND, s.start_timestamp, s.end_timestamp) < 10000 AS TINYINT) AS bounce,
  s.event_count AS event_count, s.pageview_count AS pageview_count, s.screen_count AS screen_count,
  s.autocapture_count AS autocapture_count, s.rageclick_count AS rageclick_count, s.entry_url AS entry_url,
  s.exit_url AS exit_url, s.entry_pathname AS entry_pathname, s.referring_domain AS referring_domain,
  s.utm_source AS utm_source, s.utm_medium AS utm_medium, s.utm_campaign AS utm_campaign,
  s.country_code AS country_code, s.device_type AS device_type, s.os AS os, s.browser AS browser,
  s.app_version AS app_version, s.client_id AS client_id, s.is_bot AS is_bot
FROM (
  SELECT x.session_id AS session_id, any_value(x.user_id) AS raw_user_id, min(x.start_ts) AS start_timestamp,
    max(x.end_ts) AS end_timestamp, sum(x.event_count) AS event_count, sum(x.pageview_count) AS pageview_count,
    sum(x.screen_count) AS screen_count, sum(x.autocapture_count) AS autocapture_count,
    sum(x.rageclick_count) AS rageclick_count, min_by_merge(x.entry_url) AS entry_url,
    max_by_merge(x.exit_url) AS exit_url, min_by_merge(x.entry_pathname) AS entry_pathname,
    min_by_merge(x.referring_domain) AS referring_domain,
    min_by_merge(x.utm_source) AS utm_source, min_by_merge(x.utm_medium) AS utm_medium,
    min_by_merge(x.utm_campaign) AS utm_campaign,
    min_by_merge(x.country_code) AS country_code,
    min_by_merge(x.device_type) AS device_type, min_by_merge(x.os) AS os,
    min_by_merge(x.browser) AS browser, max_by_merge(x.app_version) AS app_version,
    any_value(x.client_id) AS client_id, max(x.is_bot) AS is_bot
  FROM ket.sessions AS x
  WHERE x.env_id = '00000000-0000-0000-0000-0000000000e1'
  GROUP BY x.session_id
) AS s
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = s.raw_user_id;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.user_event_counts AS
SELECT coalesce(o.to_user_id, c.user_id) AS user_id,
  c.event AS event, c.day AS day, sum(c.count) AS count
FROM ket.user_event_counts AS c
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = c.user_id
WHERE c.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY coalesce(o.to_user_id, c.user_id), event, day;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.user_devices AS
SELECT coalesce(o.to_user_id, d.user_id) AS user_id,
  d.device_id AS device_id, min(d.first_seen) AS first_seen, max(d.last_seen) AS last_seen,
  sum(d.event_count) AS event_count, any_value(d.client_id) AS client_id, max_by_merge(d.os) AS os,
  max_by_merge(d.os_version) AS os_version, max_by_merge(d.browser) AS browser,
  max_by_merge(d.device_type) AS device_type,
  max_by_merge(d.device_model) AS device_model,
  max_by_merge(d.app_version) AS app_version
FROM ket.user_devices AS d
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = d.user_id
WHERE d.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY coalesce(o.to_user_id, d.user_id), device_id;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.groups AS
SELECT g.group_type_index AS group_type_index, g.group_key AS group_key, g.`key` AS `key`,
  max_by(g.value, g.version) AS value, max_by(g.value_type, g.version) AS value_type,
  max(g.ts) AS updated_at
FROM (SELECT * FROM ket.group_properties WHERE is_deleted = 0) AS g
WHERE g.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY group_type_index, group_key, `key`;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.cohort_members AS
SELECT m.cohort_id AS cohort_id, m.user_id AS user_id, m.version AS version, m.is_deleted AS is_deleted
FROM (SELECT * FROM ket.cohort_members WHERE is_deleted = 0) AS m
WHERE m.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.crashes AS
SELECT c.uuid AS uuid, c.ts AS `timestamp`, c.issue_id AS issue_id, c.fingerprint AS fingerprint,
  coalesce(o.to_user_id, c.user_id) AS user_id,
  c.distinct_id AS distinct_id, c.session_id AS session_id, c.device_id AS device_id, c.client_id AS client_id,
  c.release AS release, c.platform AS platform, c.level AS level,
  c.priority AS priority, c.handled AS handled, c.exception_type AS exception_type,
  c.message AS message, c.frames AS frames, c.os AS os, c.os_version AS os_version,
  c.device_model AS device_model, c.app_version AS app_version,
  c.country_code AS country_code, c.symbolicated AS symbolicated, c.properties AS properties,
  c.received_at AS received_at
FROM ket.crash_occurrences AS c
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = c.user_id
WHERE c.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.revenue AS
SELECT r.event_key AS event_key, r.ts AS `timestamp`,
  coalesce(o.to_user_id, r.user_id) AS user_id,
  r.distinct_id AS distinct_id, r.source_id AS source_id, r.provider AS provider,
  r.kind AS kind, r.customer_id AS customer_id, r.subscription_id AS subscription_id,
  r.transaction_id AS transaction_id, r.product AS product, r.plan AS plan,
  r.`interval` AS `interval`, r.interval_count AS interval_count, r.quantity AS quantity,
  r.currency AS currency, r.amount_micros AS amount_micros,
  r.reporting_currency AS reporting_currency, r.reporting_amount_micros AS reporting_amount_micros,
  r.has_mrr AS has_mrr, r.mrr_micros AS mrr_micros, r.status AS status, r.is_trial AS is_trial,
  r.period_start AS period_start, r.period_end AS period_end, r.country AS country,
  r.platform AS platform, r.properties AS properties, r.received_at AS received_at
FROM ket.revenue_events AS r
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = r.user_id
WHERE r.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.feedback AS
SELECT f.uuid AS uuid, f.ts AS `timestamp`,
  coalesce(o.to_user_id, f.user_id) AS user_id,
  f.distinct_id AS distinct_id, f.session_id AS session_id, f.client_id AS client_id,
  f.source AS source, f.survey_id AS survey_id, f.question_id AS question_id,
  f.rating AS rating, f.rating_scale AS rating_scale, f.sentiment_value AS sentiment_value,
  f.sentiment_score AS sentiment_score, f.text AS text, f.tags AS tags,
  f.ai_conversation_id AS ai_conversation_id, f.ai_message_id AS ai_message_id, f.estimated AS estimated,
  f.confidence AS confidence, f.properties AS properties, f.received_at AS received_at
FROM ket.feedback AS f
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = f.user_id
WHERE f.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.ai_requests AS
SELECT a.uuid AS uuid, a.ts AS `timestamp`, a.conversation_id AS conversation_id, a.message_id AS message_id,
  coalesce(o.to_user_id, a.user_id) AS user_id,
  a.app_user_id AS app_user_id, a.client_id AS client_id, a.virtual_key_id AS virtual_key_id,
  a.provider AS provider, a.provider_connection_id AS provider_connection_id,
  a.requested_model AS requested_model, a.model_alias AS model_alias,
  a.resolved_model AS resolved_model, a.route_reason AS route_reason,
  a.status AS status, a.http_status AS http_status, a.error_code AS error_code,
  a.stream AS stream, a.input_tokens AS input_tokens, a.output_tokens AS output_tokens,
  a.cache_read_tokens AS cache_read_tokens, a.cache_write_tokens AS cache_write_tokens,
  a.reasoning_tokens AS reasoning_tokens, a.cost_micros AS cost_micros, a.latency_ms AS latency_ms,
  a.ttft_ms AS ttft_ms, a.upstream_ms AS upstream_ms, a.cache AS cache, a.properties AS properties,
  a.received_at AS received_at, a.app AS app, a.insured AS insured,
  a.provider_cost_micros AS provider_cost_micros
FROM ket.ai_requests AS a
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = a.user_id
WHERE a.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.flag_exposures AS
SELECT x.flag_key AS flag_key, x.day AS day,
  coalesce(o.to_user_id, x.user_id) AS user_id,
  x.variant AS variant, any_value(x.flag_id) AS flag_id, any_value(x.experiment_id) AS experiment_id,
  min(x.first_ts) AS first_ts, max(x.last_ts) AS last_ts, sum(x.exposures) AS exposures,
  any_value(x.distinct_id) AS distinct_id, any_value(x.rule_id) AS rule_id, max(x.flag_version) AS flag_version
FROM ket.flag_exposures AS x
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = x.user_id
WHERE x.env_id = '00000000-0000-0000-0000-0000000000e1'
GROUP BY flag_key, day, coalesce(o.to_user_id, x.user_id), variant;

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.heatmap_points AS
SELECT h.uuid AS uuid, h.ts AS `timestamp`,
  coalesce(o.to_user_id, h.user_id) AS user_id,
  h.session_id AS session_id, h.host AS host, h.pathname AS pathname,
  h.viewport_bucket AS viewport_bucket, h.type AS type, h.x AS x, h.y AS y
FROM ket.heatmap_points AS h
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = h.user_id
WHERE h.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.behavior_vectors AS
SELECT b.space_id AS space_id, b.user_id AS user_id, b.model_version AS model_version, b.window_end AS window_end,
  b.vec AS vec, b.cluster AS cluster
FROM ket.user_behavior_vectors AS b
WHERE b.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.policy_assignments AS
SELECT a.policy_id AS policy_id, a.model_version AS model_version, a.ts AS `timestamp`, a.user_id AS user_id,
  a.assignment AS assignment, a.margin AS margin, a.sigma AS sigma, a.cluster AS cluster, a.changed AS changed,
  a.since AS since
FROM ket.policy_assignments AS a
WHERE a.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.request_traces AS
SELECT r.request_id AS request_id, r.ts AS `timestamp`, r.trace_id AS trace_id, r.root_span_id AS root_span_id,
  r.client_request_id AS client_request_id, r.type AS type, r.route AS route, r.method AS method, r.op AS op,
  r.listener AS listener, r.status AS status, r.error_code AS error_code, r.duration_us AS duration_us,
  r.ttfb_us AS ttfb_us, r.post_us AS post_us, r.bytes_in AS bytes_in, r.bytes_out AS bytes_out,
  r.country AS country, r.region AS region, r.city AS city, r.asn AS asn, r.user_agent AS user_agent,
  coalesce(o.to_user_id, r.user_id) AS user_id,
  r.distinct_id AS distinct_id, r.key_id AS key_id, r.member_id AS member_id, r.ai_request_id AS ai_request_id,
  r.model AS model, r.alias AS alias, r.provider AS provider, r.ai_cache AS ai_cache, r.script_ids AS script_ids,
  r.invocation_ids AS invocation_ids, r.cache_hits AS cache_hits, r.links AS links, r.span_count AS span_count,
  r.error_count AS error_count, r.keep_reason AS keep_reason, r.partial AS partial, r.edge_kind AS edge_kind,
  r.edge_request_id AS edge_request_id, r.edge_region AS edge_region, r.edge_queue_us AS edge_queue_us,
  r.replica_id AS replica_id, r.replica_region AS replica_region, r.deployment_id AS deployment_id
FROM ket.request_traces AS r
LEFT JOIN ket.user_overrides_map AS o ON o.env_id = '00000000-0000-0000-0000-0000000000e1' AND o.from_user_id = r.user_id
WHERE r.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.ad_spend AS
SELECT s.source_id AS source_id, s.`date` AS `date`, s.campaign_id AS campaign_id, s.ad_group_id AS ad_group_id,
  s.ad_id AS ad_id, s.platform AS platform, s.account_id AS account_id,
  s.campaign_name AS campaign_name, s.ad_group_name AS ad_group_name, s.utm_source AS utm_source,
  s.utm_medium AS utm_medium, s.utm_campaign AS utm_campaign, s.utm_content AS utm_content,
  s.utm_term AS utm_term, s.currency AS currency, s.spend_micros AS spend_micros,
  s.spend_reporting_micros AS spend_reporting_micros, s.impressions AS impressions, s.clicks AS clicks,
  s.platform_conversions AS platform_conversions,
  s.platform_conversion_value_micros AS platform_conversion_value_micros,
  s.platform_conversion_value_reporting_micros AS platform_conversion_value_reporting_micros,
  s.imported_at AS imported_at
FROM ket.ad_spend AS s
WHERE s.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.krm_samples AS
SELECT s.monitor_id AS monitor_id, s.metric AS metric, s.series_hash AS series_hash, s.ts AS `timestamp`,
  s.labels AS labels, s.kind AS kind, s.value AS value, s.v_min AS v_min, s.v_max AS v_max, s.v_p95 AS v_p95,
  s.v_count AS v_count
FROM ket.krm_samples AS s
WHERE s.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.krm_rollups AS
SELECT r.monitor_id AS monitor_id, r.res AS res, r.metric AS metric, r.series_hash AS series_hash,
  r.ts AS `timestamp`, r.labels AS labels, r.kind AS kind, r.v_min AS v_min, r.v_max AS v_max, r.v_sum AS v_sum,
  r.v_count AS v_count, CASE WHEN r.v_count > 0 THEN r.v_sum / r.v_count END AS v_avg, r.v_first AS v_first,
  r.v_last AS v_last, r.v_p95 AS v_p95, r.approx AS approx
FROM ket.krm_rollups AS r
WHERE r.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE VIEW IF NOT EXISTS ket_sql_000000000000000000000000000000e1.krm_series AS
SELECT c.monitor_id AS monitor_id, c.metric AS metric, c.series_hash AS series_hash, c.labels AS labels,
  c.kind AS kind, c.unit AS unit, c.first_seen AS first_seen, c.last_seen AS last_seen
FROM ket.krm_series AS c
WHERE c.env_id = '00000000-0000-0000-0000-0000000000e1';

CREATE USER IF NOT EXISTS 'ket_sql_000000000000000000000000000000e1'@'%' IDENTIFIED BY 'x';

SET PASSWORD FOR 'ket_sql_000000000000000000000000000000e1'@'%' = PASSWORD('x');

GRANT SELECT_PRIV ON ket_sql_000000000000000000000000000000e1.* TO 'ket_sql_000000000000000000000000000000e1'@'%';

GRANT USAGE_PRIV ON WORKLOAD GROUP 'ket_sql' TO 'ket_sql_000000000000000000000000000000e1'@'%';

SET PROPERTY FOR 'ket_sql_000000000000000000000000000000e1' 'default_workload_group' = 'ket_sql';

SET PROPERTY FOR 'ket_sql_000000000000000000000000000000e1' 'max_user_connections' = '8';

SET PROPERTY FOR 'ket_sql_000000000000000000000000000000e1' 'query_timeout' = '60';

SET PROPERTY FOR 'ket_sql_000000000000000000000000000000e1' 'exec_mem_limit' = '2000000000';

CREATE USER IF NOT EXISTS 'ket_sqlx_000000000000000000000000000000e1'@'%' IDENTIFIED BY 'x';

SET PASSWORD FOR 'ket_sqlx_000000000000000000000000000000e1'@'%' = PASSWORD('x');

GRANT SELECT_PRIV ON ket_sql_000000000000000000000000000000e1.* TO 'ket_sqlx_000000000000000000000000000000e1'@'%';

GRANT USAGE_PRIV ON WORKLOAD GROUP 'ket_sql_export' TO 'ket_sqlx_000000000000000000000000000000e1'@'%';

SET PROPERTY FOR 'ket_sqlx_000000000000000000000000000000e1' 'default_workload_group' = 'ket_sql_export';

SET PROPERTY FOR 'ket_sqlx_000000000000000000000000000000e1' 'max_user_connections' = '2';

SET PROPERTY FOR 'ket_sqlx_000000000000000000000000000000e1' 'query_timeout' = '1800';

SET PROPERTY FOR 'ket_sqlx_000000000000000000000000000000e1' 'exec_mem_limit' = '2000000000';

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.events AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_overrides_map AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.users AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_properties AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_kv_changes AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.sessions AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_event_counts AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_devices AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.group_properties AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.cohort_members AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.crash_occurrences AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.feedback AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.ai_requests AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.flag_exposures AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.heatmap_points AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.revenue_events AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.user_behavior_vectors AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.policy_assignments AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.request_traces AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.ad_spend AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.krm_samples AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.krm_rollups AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sql_000000000000000000000000000000e1 ON ket.krm_series AS RESTRICTIVE TO ket_sql_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.events AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_overrides_map AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.users AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_properties AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_kv_changes AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.sessions AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_event_counts AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_devices AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.group_properties AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.cohort_members AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.crash_occurrences AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.feedback AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.ai_requests AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.flag_exposures AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.heatmap_points AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.revenue_events AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.user_behavior_vectors AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.policy_assignments AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.request_traces AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.ad_spend AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.krm_samples AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.krm_rollups AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

CREATE ROW POLICY IF NOT EXISTS ket_sqlx_000000000000000000000000000000e1 ON ket.krm_series AS RESTRICTIVE TO ket_sqlx_000000000000000000000000000000e1
  USING (env_id = '00000000-0000-0000-0000-0000000000e1');

INSERT INTO ket.ket_editor_envs (env_hex, version) VALUES ('000000000000000000000000000000e1', 'a0679291605dd89f');
