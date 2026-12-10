-- SQL editor objects of one environment (02 §10.7.4, spike S3 fallback model plus the #33 hardening), applied lazily
-- by Ket.Query.SQL.Users as the Ket admin user; every statement is idempotent. Vars: {database} (the base database),
-- {env_id} (UUID), {env_hex} (UUID without dashes), {password}, {version} (template hash), {on_cluster} (`ON CLUSTER
-- <name>` in cluster mode, else empty), {events} (`events_dist` in cluster mode: the sharded events, else `events`)
-- and {dist_policy} (`, <db>.events_dist` in cluster mode, else empty).
--
-- The env user ket_sql_{env_hex} holds SELECT on its own view database only. The views run as the env's own
-- definer ket_sqld_{env_hex} (cannot log in), which holds SELECT on the exposed base tables and a literal row policy
-- on each of them. Two filters, both literal:
--   * the row policy: ClickHouse applies it as the first read step, before any predicate of the user's query, so a
--     throwing expression (throwIf, a failing cast) pushed down into the read never sees another env's rows. A
--     WHERE alone does not stop that: the pushed-down predicate is evaluated in the same step (found in #33);
--   * WHERE env_id = toUUID('{env_id}') in every view that reads a base table (CI ch-row-policy lints it).
-- LowCardinality columns are cast to plain types: functions on a LowCardinality column run over its dictionary, which
-- holds values of rows the row policy filtered out (an error oracle over other envs' values, found in #33).
-- A base read needs a grant here AND the row policy (users_without_row_policies_can_read_rows = true lets a definer
-- without a policy read every row): add a new exposed table to both.

CREATE USER IF NOT EXISTS ket_sqld_{env_hex} {on_cluster} IDENTIFIED WITH no_password HOST NONE;
CREATE ROW POLICY IF NOT EXISTS ket_sql_{env_hex} {on_cluster} ON {database}.events, {database}.user_id_overrides,
  {database}.users, {database}.user_properties, {database}.user_kv_changes, {database}.sessions,
  {database}.user_event_counts, {database}.user_devices, {database}.group_properties, {database}.cohort_members,
  {database}.crash_occurrences, {database}.feedback, {database}.ai_requests, {database}.flag_exposures,
  {database}.heatmap_points, {database}.revenue_events, {database}.user_behavior_vectors,
  {database}.policy_assignments, {database}.request_traces, {database}.ad_spend, {database}.krm_samples,
  {database}.krm_rollups, {database}.krm_series{dist_policy}
  USING env_id = toUUID('{env_id}') TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.events TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_id_overrides TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.users TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_properties TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_kv_changes TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.sessions TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_event_counts TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_devices TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.group_properties TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.cohort_members TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.crash_occurrences TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.feedback TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.ai_requests TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.flag_exposures TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.heatmap_points TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.revenue_events TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.user_behavior_vectors TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.policy_assignments TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.request_traces TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.ad_spend TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.krm_samples TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.krm_rollups TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.krm_series TO ket_sqld_{env_hex};
GRANT {on_cluster} SELECT ON {database}.{events} TO ket_sqld_{env_hex};

CREATE DATABASE IF NOT EXISTS ket_sql_{env_hex} {on_cluster} COMMENT '{version}';
-- views over views
GRANT {on_cluster} SELECT ON ket_sql_{env_hex}.* TO ket_sqld_{env_hex};

-- latest override per merged id (02 §10.7.4 item 4: no dictGet, dictionaries ignore row policies)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.user_id_overrides {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT o.from_user_id AS from_user_id, o.to_user_id AS to_user_id
FROM {database}.user_id_overrides AS o FINAL
WHERE o.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.events_all {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT e.uuid AS uuid, CAST(e.event, 'String') AS event, e.ts AS timestamp,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), e.user_id, o.to_user_id) AS user_id,
  e.distinct_id AS distinct_id, e.anonymous_id AS anonymous_id, e.app_user_id AS app_user_id,
  e.session_id AS session_id, e.device_id AS device_id, e.client_id AS client_id,
  CAST(e.os, 'String') AS os, CAST(e.os_version, 'String') AS os_version, CAST(e.browser, 'String') AS browser,
  CAST(e.browser_version, 'String') AS browser_version, CAST(e.device_type, 'String') AS device_type,
  CAST(e.device_model, 'String') AS device_model, CAST(e.device_manufacturer, 'String') AS device_manufacturer,
  CAST(e.app_version, 'String') AS app_version, CAST(e.app_build, 'String') AS app_build,
  CAST(e.app_namespace, 'String') AS app_namespace,
  CAST(e.lib, 'String') AS lib, CAST(e.lib_version, 'String') AS lib_version, CAST(e.locale, 'String') AS locale,
  CAST(e.timezone, 'String') AS timezone, CAST(e.country_code, 'String') AS country_code,
  CAST(e.region, 'String') AS region, CAST(e.city, 'String') AS city, e.url AS url, CAST(e.host, 'String') AS host,
  e.pathname AS pathname, e.referrer AS referrer, CAST(e.referring_domain, 'String') AS referring_domain,
  CAST(e.utm_source, 'String') AS utm_source, CAST(e.utm_medium, 'String') AS utm_medium,
  CAST(e.utm_campaign, 'String') AS utm_campaign, CAST(e.utm_content, 'String') AS utm_content,
  CAST(e.utm_term, 'String') AS utm_term, CAST(e.screen_name, 'String') AS screen_name,
  e.group_0 AS group_0, e.group_1 AS group_1, e.group_2 AS group_2, e.group_3 AS group_3, e.group_4 AS group_4,
  e.properties AS properties, e.identity_verified AS identity_verified, e.consent AS consent, e.is_bot AS is_bot,
  e.received_at AS received_at, CAST(e.source, 'String') AS source
FROM {database}.{events} AS e
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = e.user_id
WHERE e.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.events {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT * FROM ket_sql_{env_hex}.events_all WHERE is_bot = 0;

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.users {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), u.user_id, o.to_user_id) AS user_id,
  min(u.first_seen) AS first_seen, max(u.last_seen) AS last_seen, sum(u.event_count) AS event_count,
  argMaxIfMerge(u.app_user_id) AS app_user_id, CAST(argMaxMerge(u.last_country), 'String') AS last_country,
  CAST(argMaxMerge(u.last_os), 'String') AS last_os,
  CAST(argMaxMerge(u.last_app_version), 'String') AS last_app_version,
  CAST(argMinMerge(u.initial_referring_domain), 'String') AS initial_referring_domain,
  CAST(argMinMerge(u.initial_utm_source), 'String') AS initial_utm_source
FROM {database}.users AS u
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = u.user_id
WHERE u.env_id = toUUID('{env_id}')
GROUP BY user_id;

-- value is the JSON-encoded value (02 §9.2)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.user_properties_latest {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), p.user_id, o.to_user_id) AS user_id,
  p.key AS key, argMax(p.value, p.version) AS value,
  CAST(argMax(p.value_type, p.version), 'String') AS value_type, max(p.ts) AS updated_at
FROM {database}.user_properties AS p FINAL
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = p.user_id
WHERE p.env_id = toUUID('{env_id}')
GROUP BY user_id, key;

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.user_kv_latest {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), k.user_id, o.to_user_id) AS user_id,
  k.key AS key, argMax(k.value, k.version) AS value, max(k.ts) AS updated_at
FROM {database}.user_kv_changes AS k
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = k.user_id
WHERE k.env_id = toUUID('{env_id}')
GROUP BY user_id, key;

-- 02 §7.4 derived columns: duration (s), duration_ms, bounce
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.sessions {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT s.session_id AS session_id,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), s.raw_user_id, o.to_user_id) AS user_id,
  s.start_timestamp AS start_timestamp, s.end_timestamp AS end_timestamp,
  dateDiff('second', s.start_timestamp, s.end_timestamp) AS duration,
  dateDiff('millisecond', s.start_timestamp, s.end_timestamp) AS duration_ms,
  toUInt8(s.pageview_count + s.screen_count <= 1 AND duration_ms < 10000) AS bounce,
  s.event_count AS event_count, s.pageview_count AS pageview_count, s.screen_count AS screen_count,
  s.autocapture_count AS autocapture_count, s.rageclick_count AS rageclick_count, s.entry_url AS entry_url,
  s.exit_url AS exit_url, s.entry_pathname AS entry_pathname, s.referring_domain AS referring_domain,
  s.utm_source AS utm_source, s.utm_medium AS utm_medium, s.utm_campaign AS utm_campaign,
  s.country_code AS country_code, s.device_type AS device_type, s.os AS os, s.browser AS browser,
  s.app_version AS app_version, s.client_id AS client_id, s.is_bot AS is_bot
FROM (
  SELECT x.session_id AS session_id, any(x.user_id) AS raw_user_id, min(x.start_ts) AS start_timestamp,
    max(x.end_ts) AS end_timestamp, sum(x.event_count) AS event_count, sum(x.pageview_count) AS pageview_count,
    sum(x.screen_count) AS screen_count, sum(x.autocapture_count) AS autocapture_count,
    sum(x.rageclick_count) AS rageclick_count, argMinMerge(x.entry_url) AS entry_url,
    argMaxMerge(x.exit_url) AS exit_url, argMinMerge(x.entry_pathname) AS entry_pathname,
    CAST(argMinMerge(x.referring_domain), 'String') AS referring_domain,
    CAST(argMinMerge(x.utm_source), 'String') AS utm_source, CAST(argMinMerge(x.utm_medium), 'String') AS utm_medium,
    CAST(argMinMerge(x.utm_campaign), 'String') AS utm_campaign,
    CAST(argMinMerge(x.country_code), 'String') AS country_code,
    CAST(argMinMerge(x.device_type), 'String') AS device_type, CAST(argMinMerge(x.os), 'String') AS os,
    CAST(argMinMerge(x.browser), 'String') AS browser, CAST(argMaxMerge(x.app_version), 'String') AS app_version,
    any(x.client_id) AS client_id, max(x.is_bot) AS is_bot
  FROM {database}.sessions AS x
  WHERE x.env_id = toUUID('{env_id}')
  GROUP BY x.session_id
) AS s
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = s.raw_user_id;

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.user_event_counts {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), c.user_id, o.to_user_id) AS user_id,
  CAST(c.event, 'String') AS event, c.day AS day, sum(c.count) AS count
FROM {database}.user_event_counts AS c
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = c.user_id
WHERE c.env_id = toUUID('{env_id}')
GROUP BY user_id, event, day;

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.user_devices {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), d.user_id, o.to_user_id) AS user_id,
  d.device_id AS device_id, min(d.first_seen) AS first_seen, max(d.last_seen) AS last_seen,
  sum(d.event_count) AS event_count, any(d.client_id) AS client_id, CAST(argMaxMerge(d.os), 'String') AS os,
  CAST(argMaxMerge(d.os_version), 'String') AS os_version, CAST(argMaxMerge(d.browser), 'String') AS browser,
  CAST(argMaxMerge(d.device_type), 'String') AS device_type,
  CAST(argMaxMerge(d.device_model), 'String') AS device_model,
  CAST(argMaxMerge(d.app_version), 'String') AS app_version
FROM {database}.user_devices AS d
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = d.user_id
WHERE d.env_id = toUUID('{env_id}')
GROUP BY user_id, device_id;

-- latest group property per (type index, group, key); value is JSON-encoded
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.groups {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT g.group_type_index AS group_type_index, g.group_key AS group_key, g.key AS key,
  argMax(g.value, g.version) AS value, CAST(argMax(g.value_type, g.version), 'String') AS value_type,
  max(g.ts) AS updated_at
FROM {database}.group_properties AS g FINAL
WHERE g.env_id = toUUID('{env_id}')
GROUP BY group_type_index, group_key, key;

-- members are canonical ids already (02 §10.6)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.cohort_members {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT m.cohort_id AS cohort_id, m.user_id AS user_id, m.version AS version, m.is_deleted AS is_deleted
FROM {database}.cohort_members AS m FINAL
WHERE m.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.crashes {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT c.uuid AS uuid, c.ts AS timestamp, c.issue_id AS issue_id, hex(c.fingerprint) AS fingerprint,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), c.user_id, o.to_user_id) AS user_id,
  c.distinct_id AS distinct_id, c.session_id AS session_id, c.device_id AS device_id, c.client_id AS client_id,
  CAST(c.release, 'String') AS release, CAST(c.platform, 'String') AS platform, CAST(c.level, 'String') AS level,
  c.priority AS priority, c.handled AS handled, CAST(c.exception_type, 'String') AS exception_type,
  c.message AS message, c.frames AS frames, CAST(c.os, 'String') AS os, CAST(c.os_version, 'String') AS os_version,
  CAST(c.device_model, 'String') AS device_model, CAST(c.app_version, 'String') AS app_version,
  CAST(c.country_code, 'String') AS country_code, c.symbolicated AS symbolicated, c.properties AS properties,
  c.received_at AS received_at
FROM {database}.crash_occurrences AS c
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = c.user_id
WHERE c.env_id = toUUID('{env_id}');

-- revenue events (02 §7.8), each once (FINAL), amounts in micros
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.revenue {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT r.event_key AS event_key, r.ts AS timestamp,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), r.user_id, o.to_user_id) AS user_id,
  r.distinct_id AS distinct_id, r.source_id AS source_id, CAST(r.provider, 'String') AS provider,
  CAST(r.kind, 'String') AS kind, r.customer_id AS customer_id, r.subscription_id AS subscription_id,
  r.transaction_id AS transaction_id, CAST(r.product, 'String') AS product, CAST(r.plan, 'String') AS plan,
  CAST(r.interval, 'String') AS interval, r.interval_count AS interval_count, r.quantity AS quantity,
  CAST(r.currency, 'String') AS currency, r.amount_micros AS amount_micros,
  CAST(r.reporting_currency, 'String') AS reporting_currency, r.reporting_amount_micros AS reporting_amount_micros,
  r.has_mrr AS has_mrr, r.mrr_micros AS mrr_micros, CAST(r.status, 'String') AS status, r.is_trial AS is_trial,
  r.period_start AS period_start, r.period_end AS period_end, CAST(r.country, 'String') AS country,
  CAST(r.platform, 'String') AS platform, r.properties AS properties, r.received_at AS received_at
FROM {database}.revenue_events AS r FINAL
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = r.user_id
WHERE r.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.feedback {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT f.uuid AS uuid, f.ts AS timestamp,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), f.user_id, o.to_user_id) AS user_id,
  f.distinct_id AS distinct_id, f.session_id AS session_id, f.client_id AS client_id,
  CAST(f.source, 'String') AS source, f.survey_id AS survey_id, CAST(f.question_id, 'String') AS question_id,
  f.rating AS rating, f.rating_scale AS rating_scale, CAST(f.sentiment_value, 'String') AS sentiment_value,
  f.sentiment_score AS sentiment_score, f.text AS text, CAST(f.tags, 'Array(String)') AS tags,
  f.ai_conversation_id AS ai_conversation_id, f.ai_message_id AS ai_message_id, f.estimated AS estimated,
  f.confidence AS confidence, f.properties AS properties, f.received_at AS received_at
FROM {database}.feedback AS f
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = f.user_id
WHERE f.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.ai_requests {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT a.uuid AS uuid, a.ts AS timestamp, a.conversation_id AS conversation_id, a.message_id AS message_id,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), a.user_id, o.to_user_id) AS user_id,
  a.app_user_id AS app_user_id, a.client_id AS client_id, a.virtual_key_id AS virtual_key_id,
  CAST(a.provider, 'String') AS provider, a.provider_connection_id AS provider_connection_id,
  CAST(a.requested_model, 'String') AS requested_model, CAST(a.model_alias, 'String') AS model_alias,
  CAST(a.resolved_model, 'String') AS resolved_model, CAST(a.route_reason, 'String') AS route_reason,
  CAST(a.status, 'String') AS status, a.http_status AS http_status, CAST(a.error_code, 'String') AS error_code,
  a.stream AS stream, a.input_tokens AS input_tokens, a.output_tokens AS output_tokens,
  a.cache_read_tokens AS cache_read_tokens, a.cache_write_tokens AS cache_write_tokens,
  a.reasoning_tokens AS reasoning_tokens, a.cost_micros AS cost_micros, a.latency_ms AS latency_ms,
  a.ttft_ms AS ttft_ms, a.upstream_ms AS upstream_ms, a.cache AS cache, a.properties AS properties,
  a.received_at AS received_at, CAST(a.app, 'String') AS app, a.insured AS insured,
  a.provider_cost_micros AS provider_cost_micros
FROM {database}.ai_requests AS a
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = a.user_id
WHERE a.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.flag_exposures {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT CAST(x.flag_key, 'String') AS flag_key, x.day AS day,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), x.user_id, o.to_user_id) AS user_id,
  CAST(x.variant, 'String') AS variant, any(x.flag_id) AS flag_id, any(x.experiment_id) AS experiment_id,
  min(x.first_ts) AS first_ts, max(x.last_ts) AS last_ts, sum(x.exposures) AS exposures,
  any(x.distinct_id) AS distinct_id, any(x.rule_id) AS rule_id, max(x.flag_version) AS flag_version
FROM {database}.flag_exposures AS x
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = x.user_id
WHERE x.env_id = toUUID('{env_id}')
GROUP BY flag_key, day, user_id, variant;

-- click points exploded from $heatmap events (02 §10.3 heatmaps, §10.7.1)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.heatmap_points {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT h.uuid AS uuid, h.ts AS timestamp,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), h.user_id, o.to_user_id) AS user_id,
  h.session_id AS session_id, CAST(h.host, 'String') AS host, h.pathname AS pathname,
  h.viewport_bucket AS viewport_bucket, CAST(h.type, 'String') AS type, h.x AS x, h.y AS y
FROM {database}.heatmap_points AS h
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = h.user_id
WHERE h.env_id = toUUID('{env_id}');

-- behavior vectors (02 §9.6): the latest row per (space, user), each once (FINAL); user ids are canonical as of
-- the run that wrote them, vec has the model's dims (behavior_spaces.status names them), cluster 0 = none
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.behavior_vectors {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT b.space_id AS space_id, b.user_id AS user_id, b.model_version AS model_version, b.window_end AS window_end,
  b.vec AS vec, b.cluster AS cluster
FROM {database}.user_behavior_vectors AS b FINAL
WHERE b.env_id = toUUID('{env_id}');

-- policy assignments (05 §8.6.2): one row per scored user per assignment run; changed = 1 where the run rewrote
-- the user's $policy.<key> entry, since = when the current assignment began
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.policy_assignments {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT a.policy_id AS policy_id, a.model_version AS model_version, a.ts AS timestamp, a.user_id AS user_id,
  a.assignment AS assignment, a.margin AS margin, a.sigma AS sigma, a.cluster AS cluster, a.changed AS changed,
  a.since AS since
FROM {database}.policy_assignments AS a
WHERE a.env_id = toUUID('{env_id}');

-- kept request traces (13 §17.1): one row per kept request, its spans are Ket's in otel_spans (not exposed); the
-- client IP is left out (ip_mode decides whether it is stored at all)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.request_traces {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT r.request_id AS request_id, r.ts AS timestamp, r.trace_id AS trace_id, r.root_span_id AS root_span_id,
  r.client_request_id AS client_request_id, CAST(r.type, 'String') AS type, r.route AS route,
  CAST(r.method, 'String') AS method, CAST(r.op, 'String') AS op, CAST(r.listener, 'String') AS listener,
  r.status AS status, CAST(r.error_code, 'String') AS error_code, r.duration_us AS duration_us,
  r.ttfb_us AS ttfb_us, r.post_us AS post_us, r.bytes_in AS bytes_in, r.bytes_out AS bytes_out,
  CAST(r.country, 'String') AS country, r.region AS region, r.city AS city, r.asn AS asn, r.user_agent AS user_agent,
  if(o.to_user_id = toUUID('00000000-0000-0000-0000-000000000000'), r.user_id, o.to_user_id) AS user_id,
  r.distinct_id AS distinct_id, r.key_id AS key_id, r.member_id AS member_id, r.ai_request_id AS ai_request_id,
  CAST(r.model, 'String') AS model, CAST(r.alias, 'String') AS alias, CAST(r.provider, 'String') AS provider,
  CAST(r.ai_cache, 'String') AS ai_cache, r.script_ids AS script_ids, r.invocation_ids AS invocation_ids,
  r.cache_hits AS cache_hits, r.links AS links, r.span_count AS span_count, r.error_count AS error_count,
  CAST(r.keep_reason, 'String') AS keep_reason, r.partial AS partial, CAST(r.edge_kind, 'String') AS edge_kind,
  r.edge_request_id AS edge_request_id, CAST(r.edge_region, 'String') AS edge_region,
  r.edge_queue_us AS edge_queue_us, r.replica_id AS replica_id, CAST(r.replica_region, 'String') AS replica_region,
  r.deployment_id AS deployment_id
FROM {database}.request_traces AS r
LEFT JOIN ket_sql_{env_hex}.user_id_overrides AS o ON o.from_user_id = r.user_id
WHERE r.env_id = toUUID('{env_id}');

-- ad spend (22 §9, §23.1): one row per source, reporting day and object, the newest version (FINAL)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.ad_spend {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT s.source_id AS source_id, s.date AS date, s.campaign_id AS campaign_id, s.ad_group_id AS ad_group_id,
  s.ad_id AS ad_id, CAST(s.platform, 'String') AS platform, s.account_id AS account_id,
  s.campaign_name AS campaign_name, s.ad_group_name AS ad_group_name, CAST(s.utm_source, 'String') AS utm_source,
  CAST(s.utm_medium, 'String') AS utm_medium, s.utm_campaign AS utm_campaign, s.utm_content AS utm_content,
  s.utm_term AS utm_term, CAST(s.currency, 'String') AS currency, s.spend_micros AS spend_micros,
  s.spend_reporting_micros AS spend_reporting_micros, s.impressions AS impressions, s.clicks AS clicks,
  s.platform_conversions AS platform_conversions,
  s.platform_conversion_value_micros AS platform_conversion_value_micros,
  s.platform_conversion_value_reporting_micros AS platform_conversion_value_reporting_micros,
  s.imported_at AS imported_at
FROM {database}.ad_spend AS s FINAL
WHERE s.env_id = toUUID('{env_id}');

-- KRM machine metrics (26 §12, §15.1): raw points, 1 m / 1 h / 1 d rollups (res in seconds; v_avg = v_sum / v_count,
-- a counter's v_sum is its increase in the bucket) and the series catalog; labels drop `monitor` (monitor_id)
CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.krm_samples {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT s.monitor_id AS monitor_id, CAST(s.metric, 'String') AS metric, s.series_hash AS series_hash,
  s.ts AS timestamp, s.labels AS labels, CAST(s.kind, 'String') AS kind, s.value AS value, s.v_min AS v_min,
  s.v_max AS v_max, s.v_p95 AS v_p95, s.v_count AS v_count
FROM {database}.krm_samples AS s FINAL
WHERE s.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.krm_rollups {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT r.monitor_id AS monitor_id, r.res AS res, CAST(r.metric, 'String') AS metric, r.series_hash AS series_hash,
  r.ts AS timestamp, r.labels AS labels, CAST(r.kind, 'String') AS kind, r.v_min AS v_min, r.v_max AS v_max,
  r.v_sum AS v_sum, r.v_count AS v_count, CASE WHEN r.v_count > 0 THEN r.v_sum / r.v_count END AS v_avg,
  r.v_first AS v_first, r.v_last AS v_last, r.v_p95 AS v_p95, r.approx AS approx
FROM {database}.krm_rollups AS r FINAL
WHERE r.env_id = toUUID('{env_id}');

CREATE VIEW IF NOT EXISTS ket_sql_{env_hex}.krm_series {on_cluster} DEFINER = ket_sqld_{env_hex} SQL SECURITY DEFINER AS
SELECT c.monitor_id AS monitor_id, CAST(c.metric, 'String') AS metric, c.series_hash AS series_hash,
  c.labels AS labels, CAST(c.kind, 'String') AS kind, CAST(c.unit, 'String') AS unit, c.first_seen AS first_seen,
  c.last_seen AS last_seen
FROM {database}.krm_series AS c FINAL
WHERE c.env_id = toUUID('{env_id}');

CREATE USER IF NOT EXISTS ket_sql_{env_hex} {on_cluster} IDENTIFIED WITH sha256_password BY '{password}'
  DEFAULT DATABASE ket_sql_{env_hex} SETTINGS PROFILE 'ket_sql';
-- a changed KET_SECRET_KEY_BASE takes effect on the next boot
ALTER USER ket_sql_{env_hex} {on_cluster} IDENTIFIED WITH sha256_password BY '{password}'
  DEFAULT DATABASE ket_sql_{env_hex} SETTINGS PROFILE 'ket_sql';
GRANT {on_cluster} SELECT ON ket_sql_{env_hex}.* TO ket_sql_{env_hex};

-- ad-hoc exports (02 §12.2): the same views under the export caps (profile ket_sql_export)
CREATE USER IF NOT EXISTS ket_sqlx_{env_hex} {on_cluster} IDENTIFIED WITH sha256_password BY '{password}'
  DEFAULT DATABASE ket_sql_{env_hex} SETTINGS PROFILE 'ket_sql_export';
ALTER USER ket_sqlx_{env_hex} {on_cluster} IDENTIFIED WITH sha256_password BY '{password}'
  DEFAULT DATABASE ket_sql_{env_hex} SETTINGS PROFILE 'ket_sql_export';
GRANT {on_cluster} SELECT ON ket_sql_{env_hex}.* TO ket_sqlx_{env_hex};
