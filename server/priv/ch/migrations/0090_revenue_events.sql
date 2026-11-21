-- Revenue analytics (01 §1 "Revenue analytics", 02 §7.8): one normalized row per provider event of a Ket.Revenue
-- source (Stripe, App Store Server Notifications V2, Google Play RTDN), written through the WAL by the
-- revenue_events batcher. event_key is the provider's idempotency id: a redelivered or backfilled event replaces
-- its row (queries read FINAL). Amounts are micros; reporting_* is the env's reporting currency at ingest time.
-- has_mrr = 1 rows set the subscription's MRR state (mrr_micros, reporting currency) from ts on; the metrics
-- derive movements from consecutive states, so out-of-order deliveries are ordered by ts at query time.
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id,distinct_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.revenue_events {on_cluster}
(
  env_id UUID, source_id String, provider LowCardinality(String), event_key String,
  kind LowCardinality(String), ts DateTime64(3, 'UTC'),
  user_id UUID, distinct_id String, customer_id String, subscription_id String, transaction_id String,
  product LowCardinality(String), plan LowCardinality(String), interval LowCardinality(String),
  interval_count UInt16, quantity UInt32,
  currency LowCardinality(String), amount_micros Int64,
  reporting_currency LowCardinality(String), reporting_amount_micros Int64,
  has_mrr UInt8, mrr_micros Int64, status LowCardinality(String), is_trial UInt8,
  period_start DateTime64(3, 'UTC'), period_end DateTime64(3, 'UTC'),
  country LowCardinality(String), platform LowCardinality(String),
  properties String CODEC(ZSTD(3)),
  received_at DateTime64(3, 'UTC'), version UInt64,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}ReplacingMergeTree(version)
ORDER BY (env_id, source_id, event_key)
SETTINGS non_replicated_deduplication_window = 1000;
