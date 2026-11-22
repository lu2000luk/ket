-- 04 §15.3, §25.8 (#168): one row per (item or sampled request, subject, evaluator) of an eval run (`run_id`) or an
-- online eval (`online_eval_id`), written by `Ket.AI.Evals.Results`. `output` is the scored model text (online:
-- a live response), so the table is not in the SQL editor; rows carry no user column and expire after 90 days.
-- ket:sql_exposed: false
-- ket:dsr exempt=no-user-column (eval rows expire after 90 days)
CREATE TABLE IF NOT EXISTS {database}.ai_eval_results {on_cluster}
(
  env_id              UUID,
  ts                  DateTime64(3, 'UTC'),
  run_id              String,
  online_eval_id      String,
  item_id             String,
  request_id          String,
  subject             String,
  subject_index       UInt8,
  evaluator_id        String,
  evaluator_kind      LowCardinality(String),
  score               Nullable(Float64),
  passed              Nullable(UInt8),
  reason              String CODEC(ZSTD(3)),
  error               String,
  output              String CODEC(ZSTD(3)),
  subject_cost_micros Int64,
  eval_cost_micros    Int64,
  latency_ms          UInt32
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, run_id, online_eval_id, ts)
TTL toDateTime(ts) + INTERVAL 90 DAY;
