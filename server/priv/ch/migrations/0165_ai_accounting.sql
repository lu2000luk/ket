-- 04 §25.4 (#165): app attribution and zero-completion insurance on the AI request row and in the spend rollups.
-- app = ket-app, else X-Title, else the HTTP-Referer host ('' = none); insured = 1 when the request ended with no
-- output tokens and a provider error or an empty response: cost_micros is 0 and the spend rollups count no tokens
-- for it, provider_cost_micros keeps what the provider would have charged (reconciliation).
ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS app LowCardinality(String);

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS insured UInt8;

ALTER TABLE {database}.ai_requests {on_cluster} ADD COLUMN IF NOT EXISTS provider_cost_micros Int64;

-- the rollups gain app as the last sorting-key column (allowed in the same ALTER that adds it)
ALTER TABLE {database}.ai_spend_15m {on_cluster} ADD COLUMN IF NOT EXISTS app LowCardinality(String),
  MODIFY ORDER BY (env_id, bucket, key_id, user_id, alias_id, provider_id, model_kind, upstream_model, app);

ALTER TABLE {database}.ai_spend_daily {on_cluster} ADD COLUMN IF NOT EXISTS app LowCardinality(String),
  MODIFY ORDER BY (env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model, app);

DROP VIEW IF EXISTS {database}.ai_spend_daily_mv {on_cluster};

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.ai_spend_daily_mv {on_cluster} TO {database}.ai_spend_daily AS
SELECT env_id, toDate(ts) AS day, key_id, user_id, alias_id, provider_connection_id AS provider_id, model_kind,
  resolved_model AS upstream_model, app, count() AS requests,
  sum(if(insured = 1, 0, toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens)) AS tokens,
  sum(toUInt64(greatest(cost_micros, 0))) AS cost_micros, sum(toUInt64(if(insured = 1, 0, cache_read_tokens))) AS cache_read
FROM {database}.ai_requests
GROUP BY env_id, day, key_id, user_id, alias_id, provider_id, model_kind, upstream_model, app;

DROP VIEW IF EXISTS {database}.ai_spend_15m_mv {on_cluster};

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.ai_spend_15m_mv {on_cluster} TO {database}.ai_spend_15m AS
SELECT env_id, toStartOfFifteenMinutes(ts) AS bucket, key_id, user_id, alias_id,
  provider_connection_id AS provider_id, model_kind, resolved_model AS upstream_model, app, count() AS requests,
  sum(if(insured = 1, 0, toUInt64(input_tokens) + output_tokens + cache_read_tokens + cache_write_tokens)) AS tokens,
  sum(toUInt64(greatest(cost_micros, 0))) AS cost_micros, sum(toUInt64(if(insured = 1, 0, cache_read_tokens))) AS cache_read
FROM {database}.ai_requests
GROUP BY env_id, bucket, key_id, user_id, alias_id, provider_id, model_kind, upstream_model, app;
