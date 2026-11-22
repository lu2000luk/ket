-- Satisfaction estimates (04 §13.3, §17.2, #81): one row per estimate of an assistant message (`msg_`); the newest
-- `ts` wins (stage provisional → final → updated). Added over the plan's DDL: `features` (the model inputs, numbers
-- only, so final estimates and training never re-read request bodies), `label` / `label_weight` (the explicit
-- sentiment score 0..1, or the LLM judge's weak label at weight 0.3), `judge` (1..5, 0 = not judged), `updates`
-- (late re-estimates, capped at 3) and `project_id` (training is per project). `message_id` / `conversation_id` are the
-- `msg_` / `cnv_` text ids, as in `ai_requests` and the `$ai_interaction` props they join with. Zero UUID = none (OD-65).
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.ai_satisfaction_estimates {on_cluster}
(
  env_id UUID, project_id UUID, ts DateTime64(3, 'UTC'), message_id String, conversation_id String, user_id UUID,
  alias_id UUID, upstream_model LowCardinality(String), msg_ts DateTime64(3, 'UTC'),
  stage LowCardinality(String), model_version LowCardinality(String), score Float32, predicted_rating UInt8,
  predicted_value LowCardinality(String), confidence Float32,
  top_factors Map(LowCardinality(String), Float32), features Map(LowCardinality(String), Float32),
  explicit_rating Nullable(UInt8), label Nullable(Float32), label_weight Float32, judge UInt8, updates UInt8,
  retention_days UInt16,
  INDEX idx_conv conversation_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree(ts)
PARTITION BY toYYYYMM(msg_ts)
ORDER BY (env_id, message_id)
TTL toDateTime(msg_ts) + toIntervalDay(retention_days);
