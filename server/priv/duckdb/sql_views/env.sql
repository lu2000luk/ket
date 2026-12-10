-- SQL editor views of one environment on DuckDB (11 §4.4, as built #194): the same names and columns as the
-- ClickHouse views (priv/ch/sql_views/env.sql), each filtering env_id literally. DuckDB has no users or grants:
-- Ket.Analytics.DuckDB.Editor accepts only SELECTs whose every table reference is one of these views (or a CTE),
-- checked on DuckDB's parse tree. Vars: {database} (the Ket schema), {env_id} (UUID), {env_hex}, {version}.
-- Ported from env.sql by fixed rules: no FINAL (keyed tables hold one row per key; deleted rows are filtered),
-- merged states read with arg_max/arg_min over their __k columns, an unmatched override is NULL (coalesce), and
-- GROUP BY ALL (DuckDB binds a GROUP BY name to a source column before a select alias).

CREATE SCHEMA IF NOT EXISTS ket_sql_{env_hex};

-- latest override per merged id (02 §10.7.4 item 4: no dictGet, dictionaries ignore row policies)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.user_id_overrides AS
SELECT o.from_user_id AS from_user_id, o.to_user_id AS to_user_id
FROM {database}.user_id_overrides AS o
WHERE o.env_id = CAST('{env_id}' AS UUID) AND o.is_deleted = 0;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.events_all AS
SELECT e.uuid AS uuid, CAST(e.event AS VARCHAR) AS event, e.ts AS timestamp,
  coalesce(o.to_user_id, e.user_id) AS user_id,
  e.distinct_id AS distinct_id, e.anonymous_id AS anonymous_id, e.app_user_id AS app_user_id,
  e.session_id AS session_id, e.device_id AS device_id, e.client_id AS client_id,
  CAST(e.os AS VARCHAR) AS os, CAST(e.os_version AS VARCHAR) AS os_version, CAST(e.browser AS VARCHAR) AS browser,
  CAST(e.browser_version AS VARCHAR) AS browser_version, CAST(e.device_type AS VARCHAR) AS device_type,
  CAST(e.device_model AS VARCHAR) AS device_model, CAST(e.device_manufacturer AS VARCHAR) AS device_manufacturer,
  CAST(e.app_version AS VARCHAR) AS app_version, CAST(e.app_build AS VARCHAR) AS app_build,
  CAST(e.app_namespace AS VARCHAR) AS app_namespace,
  CAST(e.lib AS VARCHAR) AS lib, CAST(e.lib_version AS VARCHAR) AS lib_version, CAST(e.locale AS VARCHAR) AS locale,
  CAST(e.timezone AS VARCHAR) AS timezone, CAST(e.country_code AS VARCHAR) AS country_code,
  CAST(e.region AS VARCHAR) AS region, CAST(e.city AS VARCHAR) AS city, e.url AS url, CAST(e.host AS VARCHAR) AS host,
  e.pathname AS pathname, e.referrer AS referrer, CAST(e.referring_domain AS VARCHAR) AS referring_domain,
  CAST(e.utm_source AS VARCHAR) AS utm_source, CAST(e.utm_medium AS VARCHAR) AS utm_medium,
  CAST(e.utm_campaign AS VARCHAR) AS utm_campaign, CAST(e.utm_content AS VARCHAR) AS utm_content,
  CAST(e.utm_term AS VARCHAR) AS utm_term, CAST(e.screen_name AS VARCHAR) AS screen_name,
  e.group_0 AS group_0, e.group_1 AS group_1, e.group_2 AS group_2, e.group_3 AS group_3, e.group_4 AS group_4,
  e.properties AS properties, e.identity_verified AS identity_verified, e.consent AS consent, e.is_bot AS is_bot,
  e.received_at AS received_at, CAST(e.source AS VARCHAR) AS source
FROM {database}.events AS e
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = e.user_id
WHERE e.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.events AS
SELECT * FROM ket_sql_{env_hex}.events_all WHERE is_bot = 0;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.users AS
SELECT coalesce(o.to_user_id, u.user_id) AS user_id,
  min(u.first_seen) AS first_seen, max(u.last_seen) AS last_seen, sum(u.event_count) AS event_count,
  arg_max(u.app_user_id, u.app_user_id__k) AS app_user_id, CAST(arg_max(u.last_country, u.last_country__k) AS VARCHAR) AS last_country,
  CAST(arg_max(u.last_os, u.last_os__k) AS VARCHAR) AS last_os,
  CAST(arg_max(u.last_app_version, u.last_app_version__k) AS VARCHAR) AS last_app_version,
  CAST(arg_min(u.initial_referring_domain, u.initial_referring_domain__k) AS VARCHAR) AS initial_referring_domain,
  CAST(arg_min(u.initial_utm_source, u.initial_utm_source__k) AS VARCHAR) AS initial_utm_source
FROM {database}.users AS u
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = u.user_id
WHERE u.env_id = CAST('{env_id}' AS UUID)
GROUP BY ALL;

-- value is the JSON-encoded value (02 §9.2)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.user_properties_latest AS
SELECT coalesce(o.to_user_id, p.user_id) AS user_id,
  p.key AS key, arg_max(p.value, p.version) AS value,
  CAST(arg_max(p.value_type, p.version) AS VARCHAR) AS value_type, max(p.ts) AS updated_at
FROM {database}.user_properties AS p
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = p.user_id
WHERE p.env_id = CAST('{env_id}' AS UUID) AND p.is_deleted = 0
GROUP BY ALL;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.user_kv_latest AS
SELECT coalesce(o.to_user_id, k.user_id) AS user_id,
  k.key AS key, arg_max(k.value, k.version) AS value, max(k.ts) AS updated_at
FROM {database}.user_kv_changes AS k
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = k.user_id
WHERE k.env_id = CAST('{env_id}' AS UUID)
GROUP BY ALL;

-- 02 §7.4 derived columns: duration (s), duration_ms, bounce
CREATE OR REPLACE VIEW ket_sql_{env_hex}.sessions AS
SELECT s.session_id AS session_id,
  coalesce(o.to_user_id, s.raw_user_id) AS user_id,
  s.start_timestamp AS start_timestamp, s.end_timestamp AS end_timestamp,
  date_diff('second', s.start_timestamp, s.end_timestamp) AS duration,
  date_diff('millisecond', s.start_timestamp, s.end_timestamp) AS duration_ms,
  CAST(s.pageview_count + s.screen_count <= 1 AND duration_ms < 10000 AS UTINYINT) AS bounce,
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
    sum(x.rageclick_count) AS rageclick_count, arg_min(x.entry_url, x.entry_url__k) AS entry_url,
    arg_max(x.exit_url, x.exit_url__k) AS exit_url, arg_min(x.entry_pathname, x.entry_pathname__k) AS entry_pathname,
    CAST(arg_min(x.referring_domain, x.referring_domain__k) AS VARCHAR) AS referring_domain,
    CAST(arg_min(x.utm_source, x.utm_source__k) AS VARCHAR) AS utm_source, CAST(arg_min(x.utm_medium, x.utm_medium__k) AS VARCHAR) AS utm_medium,
    CAST(arg_min(x.utm_campaign, x.utm_campaign__k) AS VARCHAR) AS utm_campaign,
    CAST(arg_min(x.country_code, x.country_code__k) AS VARCHAR) AS country_code,
    CAST(arg_min(x.device_type, x.device_type__k) AS VARCHAR) AS device_type, CAST(arg_min(x.os, x.os__k) AS VARCHAR) AS os,
    CAST(arg_min(x.browser, x.browser__k) AS VARCHAR) AS browser, CAST(arg_max(x.app_version, x.app_version__k) AS VARCHAR) AS app_version,
    any_value(x.client_id) AS client_id, max(x.is_bot) AS is_bot
  FROM {database}.sessions AS x
  WHERE x.env_id = CAST('{env_id}' AS UUID)
  GROUP BY ALL
) AS s
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = s.raw_user_id;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.user_event_counts AS
SELECT coalesce(o.to_user_id, c.user_id) AS user_id,
  CAST(c.event AS VARCHAR) AS event, c.day AS day, sum(c.count) AS count
FROM {database}.user_event_counts AS c
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = c.user_id
WHERE c.env_id = CAST('{env_id}' AS UUID)
GROUP BY ALL;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.user_devices AS
SELECT coalesce(o.to_user_id, d.user_id) AS user_id,
  d.device_id AS device_id, min(d.first_seen) AS first_seen, max(d.last_seen) AS last_seen,
  sum(d.event_count) AS event_count, any_value(d.client_id) AS client_id, CAST(arg_max(d.os, d.os__k) AS VARCHAR) AS os,
  CAST(arg_max(d.os_version, d.os_version__k) AS VARCHAR) AS os_version, CAST(arg_max(d.browser, d.browser__k) AS VARCHAR) AS browser,
  CAST(arg_max(d.device_type, d.device_type__k) AS VARCHAR) AS device_type,
  CAST(arg_max(d.device_model, d.device_model__k) AS VARCHAR) AS device_model,
  CAST(arg_max(d.app_version, d.app_version__k) AS VARCHAR) AS app_version
FROM {database}.user_devices AS d
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = d.user_id
WHERE d.env_id = CAST('{env_id}' AS UUID)
GROUP BY ALL;

-- latest group property per (type index, group, key); value is JSON-encoded
CREATE OR REPLACE VIEW ket_sql_{env_hex}.groups AS
SELECT g.group_type_index AS group_type_index, g.group_key AS group_key, g.key AS key,
  arg_max(g.value, g.version) AS value, CAST(arg_max(g.value_type, g.version) AS VARCHAR) AS value_type,
  max(g.ts) AS updated_at
FROM {database}.group_properties AS g
WHERE g.env_id = CAST('{env_id}' AS UUID) AND g.is_deleted = 0
GROUP BY ALL;

-- members are canonical ids already (02 §10.6)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.cohort_members AS
SELECT m.cohort_id AS cohort_id, m.user_id AS user_id, m.version AS version, m.is_deleted AS is_deleted
FROM {database}.cohort_members AS m
WHERE m.env_id = CAST('{env_id}' AS UUID) AND m.is_deleted = 0;

CREATE OR REPLACE VIEW ket_sql_{env_hex}.crashes AS
SELECT c.uuid AS uuid, c.ts AS timestamp, c.issue_id AS issue_id, hex(c.fingerprint) AS fingerprint,
  coalesce(o.to_user_id, c.user_id) AS user_id,
  c.distinct_id AS distinct_id, c.session_id AS session_id, c.device_id AS device_id, c.client_id AS client_id,
  CAST(c.release AS VARCHAR) AS release, CAST(c.platform AS VARCHAR) AS platform, CAST(c.level AS VARCHAR) AS level,
  c.priority AS priority, c.handled AS handled, CAST(c.exception_type AS VARCHAR) AS exception_type,
  c.message AS message, c.frames AS frames, CAST(c.os AS VARCHAR) AS os, CAST(c.os_version AS VARCHAR) AS os_version,
  CAST(c.device_model AS VARCHAR) AS device_model, CAST(c.app_version AS VARCHAR) AS app_version,
  CAST(c.country_code AS VARCHAR) AS country_code, c.symbolicated AS symbolicated, c.properties AS properties,
  c.received_at AS received_at
FROM {database}.crash_occurrences AS c
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = c.user_id
WHERE c.env_id = CAST('{env_id}' AS UUID);

-- revenue events (02 §7.8), each once (FINAL), amounts in micros
CREATE OR REPLACE VIEW ket_sql_{env_hex}.revenue AS
SELECT r.event_key AS event_key, r.ts AS timestamp,
  coalesce(o.to_user_id, r.user_id) AS user_id,
  r.distinct_id AS distinct_id, r.source_id AS source_id, CAST(r.provider AS VARCHAR) AS provider,
  CAST(r.kind AS VARCHAR) AS kind, r.customer_id AS customer_id, r.subscription_id AS subscription_id,
  r.transaction_id AS transaction_id, CAST(r.product AS VARCHAR) AS product, CAST(r.plan AS VARCHAR) AS plan,
  CAST(r.interval AS VARCHAR) AS interval, r.interval_count AS interval_count, r.quantity AS quantity,
  CAST(r.currency AS VARCHAR) AS currency, r.amount_micros AS amount_micros,
  CAST(r.reporting_currency AS VARCHAR) AS reporting_currency, r.reporting_amount_micros AS reporting_amount_micros,
  r.has_mrr AS has_mrr, r.mrr_micros AS mrr_micros, CAST(r.status AS VARCHAR) AS status, r.is_trial AS is_trial,
  r.period_start AS period_start, r.period_end AS period_end, CAST(r.country AS VARCHAR) AS country,
  CAST(r.platform AS VARCHAR) AS platform, r.properties AS properties, r.received_at AS received_at
FROM {database}.revenue_events AS r
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = r.user_id
WHERE r.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.feedback AS
SELECT f.uuid AS uuid, f.ts AS timestamp,
  coalesce(o.to_user_id, f.user_id) AS user_id,
  f.distinct_id AS distinct_id, f.session_id AS session_id, f.client_id AS client_id,
  CAST(f.source AS VARCHAR) AS source, f.survey_id AS survey_id, CAST(f.question_id AS VARCHAR) AS question_id,
  f.rating AS rating, f.rating_scale AS rating_scale, CAST(f.sentiment_value AS VARCHAR) AS sentiment_value,
  f.sentiment_score AS sentiment_score, f.text AS text, CAST(f.tags AS VARCHAR[]) AS tags,
  f.ai_conversation_id AS ai_conversation_id, f.ai_message_id AS ai_message_id, f.estimated AS estimated,
  f.confidence AS confidence, f.properties AS properties, f.received_at AS received_at
FROM {database}.feedback AS f
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = f.user_id
WHERE f.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.ai_requests AS
SELECT a.uuid AS uuid, a.ts AS timestamp, a.conversation_id AS conversation_id, a.message_id AS message_id,
  coalesce(o.to_user_id, a.user_id) AS user_id,
  a.app_user_id AS app_user_id, a.client_id AS client_id, a.virtual_key_id AS virtual_key_id,
  CAST(a.provider AS VARCHAR) AS provider, a.provider_connection_id AS provider_connection_id,
  CAST(a.requested_model AS VARCHAR) AS requested_model, CAST(a.model_alias AS VARCHAR) AS model_alias,
  CAST(a.resolved_model AS VARCHAR) AS resolved_model, CAST(a.route_reason AS VARCHAR) AS route_reason,
  CAST(a.status AS VARCHAR) AS status, a.http_status AS http_status, CAST(a.error_code AS VARCHAR) AS error_code,
  a.stream AS stream, a.input_tokens AS input_tokens, a.output_tokens AS output_tokens,
  a.cache_read_tokens AS cache_read_tokens, a.cache_write_tokens AS cache_write_tokens,
  a.reasoning_tokens AS reasoning_tokens, a.cost_micros AS cost_micros, a.latency_ms AS latency_ms,
  a.ttft_ms AS ttft_ms, a.upstream_ms AS upstream_ms, a.cache AS cache, a.properties AS properties,
  a.received_at AS received_at, CAST(a.app AS VARCHAR) AS app, a.insured AS insured,
  a.provider_cost_micros AS provider_cost_micros
FROM {database}.ai_requests AS a
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = a.user_id
WHERE a.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.flag_exposures AS
SELECT CAST(x.flag_key AS VARCHAR) AS flag_key, x.day AS day,
  coalesce(o.to_user_id, x.user_id) AS user_id,
  CAST(x.variant AS VARCHAR) AS variant, any_value(x.flag_id) AS flag_id, any_value(x.experiment_id) AS experiment_id,
  min(x.first_ts) AS first_ts, max(x.last_ts) AS last_ts, sum(x.exposures) AS exposures,
  any_value(x.distinct_id) AS distinct_id, any_value(x.rule_id) AS rule_id, max(x.flag_version) AS flag_version
FROM {database}.flag_exposures AS x
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = x.user_id
WHERE x.env_id = CAST('{env_id}' AS UUID)
GROUP BY ALL;

-- click points exploded from $heatmap events (02 §10.3 heatmaps, §10.7.1)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.heatmap_points AS
SELECT h.uuid AS uuid, h.ts AS timestamp,
  coalesce(o.to_user_id, h.user_id) AS user_id,
  h.session_id AS session_id, CAST(h.host AS VARCHAR) AS host, h.pathname AS pathname,
  h.viewport_bucket AS viewport_bucket, CAST(h.type AS VARCHAR) AS type, h.x AS x, h.y AS y
FROM {database}.heatmap_points AS h
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = h.user_id
WHERE h.env_id = CAST('{env_id}' AS UUID);

-- behavior vectors (02 §9.6): the latest row per (space, user), each once (FINAL); user ids are canonical as of
-- the run that wrote them, vec has the model's dims (behavior_spaces.status names them), cluster 0 = none
CREATE OR REPLACE VIEW ket_sql_{env_hex}.behavior_vectors AS
SELECT b.space_id AS space_id, b.user_id AS user_id, b.model_version AS model_version, b.window_end AS window_end,
  b.vec AS vec, b.cluster AS cluster
FROM {database}.user_behavior_vectors AS b
WHERE b.env_id = CAST('{env_id}' AS UUID);

-- policy assignments (05 §8.6.2): one row per scored user per assignment run; changed = 1 where the run rewrote
-- the user's $policy.<key> entry, since = when the current assignment began
CREATE OR REPLACE VIEW ket_sql_{env_hex}.policy_assignments AS
SELECT a.policy_id AS policy_id, a.model_version AS model_version, a.ts AS timestamp, a.user_id AS user_id,
  a.assignment AS assignment, a.margin AS margin, a.sigma AS sigma, a.cluster AS cluster, a.changed AS changed,
  a.since AS since
FROM {database}.policy_assignments AS a
WHERE a.env_id = CAST('{env_id}' AS UUID);

-- kept request traces (13 §17.1); the client IP is left out
CREATE OR REPLACE VIEW ket_sql_{env_hex}.request_traces AS
SELECT r.request_id AS request_id, r.ts AS timestamp, r.trace_id AS trace_id, r.root_span_id AS root_span_id,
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
FROM {database}.request_traces AS r
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = r.user_id
WHERE r.env_id = CAST('{env_id}' AS UUID);

-- ad spend (22 §9, §23.1): one row per source, reporting day and object (keyed: the newest version)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.ad_spend AS
SELECT s.source_id AS source_id, s.date AS date, s.campaign_id AS campaign_id, s.ad_group_id AS ad_group_id,
  s.ad_id AS ad_id, s.platform AS platform, s.account_id AS account_id,
  s.campaign_name AS campaign_name, s.ad_group_name AS ad_group_name, s.utm_source AS utm_source,
  s.utm_medium AS utm_medium, s.utm_campaign AS utm_campaign, s.utm_content AS utm_content,
  s.utm_term AS utm_term, s.currency AS currency, s.spend_micros AS spend_micros,
  s.spend_reporting_micros AS spend_reporting_micros, s.impressions AS impressions, s.clicks AS clicks,
  s.platform_conversions AS platform_conversions,
  s.platform_conversion_value_micros AS platform_conversion_value_micros,
  s.platform_conversion_value_reporting_micros AS platform_conversion_value_reporting_micros,
  s.imported_at AS imported_at
FROM {database}.ad_spend AS s
WHERE s.env_id = CAST('{env_id}' AS UUID);

-- KRM machine metrics (26 §12, §15.1): raw points, 1 m / 1 h / 1 d rollups (res in seconds; v_avg = v_sum / v_count,
-- a counter's v_sum is its increase in the bucket) and the series catalog (keyed: the newest row)
CREATE OR REPLACE VIEW ket_sql_{env_hex}.krm_samples AS
SELECT s.monitor_id AS monitor_id, s.metric AS metric, s.series_hash AS series_hash, s.ts AS timestamp,
  s.labels AS labels, s.kind AS kind, s.value AS value, s.v_min AS v_min, s.v_max AS v_max, s.v_p95 AS v_p95,
  s.v_count AS v_count
FROM {database}.krm_samples AS s
WHERE s.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.krm_rollups AS
SELECT r.monitor_id AS monitor_id, r.res AS res, r.metric AS metric, r.series_hash AS series_hash,
  r.ts AS timestamp, r.labels AS labels, r.kind AS kind, r.v_min AS v_min, r.v_max AS v_max, r.v_sum AS v_sum,
  r.v_count AS v_count, CASE WHEN r.v_count > 0 THEN r.v_sum / r.v_count END AS v_avg, r.v_first AS v_first,
  r.v_last AS v_last, r.v_p95 AS v_p95, r.approx AS approx
FROM {database}.krm_rollups AS r
WHERE r.env_id = CAST('{env_id}' AS UUID);

CREATE OR REPLACE VIEW ket_sql_{env_hex}.krm_series AS
SELECT c.monitor_id AS monitor_id, c.metric AS metric, c.series_hash AS series_hash, c.labels AS labels,
  c.kind AS kind, c.unit AS unit, c.first_seen AS first_seen, c.last_seen AS last_seen
FROM {database}.krm_series AS c
WHERE c.env_id = CAST('{env_id}' AS UUID);
