-- Messaging delivery log (05 §2.4, R-28, #116): one row per status transition of a delivery (`dlv_`): queued,
-- deferred, suppressed, sent, failed from the send pipeline (Ket.Messaging.Send) and delivered, bounced,
-- complained, opened, clicked, unsubscribed from provider callbacks (Ket.Messaging.Callbacks), written by the
-- Ket.Messaging.Log batcher. Ids are the 16 bytes of the Ket ids, zero UUID = none (OD-65). `source` is
-- journey|broadcast|api|script|agent|test. retention_days is the env's `deliveries` retention.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.deliveries {on_cluster}
(
  env_id UUID, ts DateTime64(3, 'UTC'), delivery_id UUID, user_id UUID, channel LowCardinality(String),
  provider LowCardinality(String), connection_id UUID, template_id UUID, template_version UInt32, journey_id UUID,
  journey_version UInt32, node_id LowCardinality(String), topic LowCardinality(String),
  category LowCardinality(String), source LowCardinality(String), status LowCardinality(String),
  reason LowCardinality(String), provider_message_id String, cost_micros Int64, retention_days UInt16,
  INDEX idx_delivery delivery_id TYPE bloom_filter GRANULARITY 4,
  INDEX idx_user user_id TYPE bloom_filter GRANULARITY 4
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, toDate(ts), journey_id, delivery_id, ts)
TTL toDateTime(least(ts + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')))
SETTINGS non_replicated_deduplication_window = 1000;
