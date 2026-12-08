-- Broadcast recipients (22 §5.1, §7.1, §23.1, R-41, #418): the snapshot of one broadcast run (`run_id`, a
-- `broadcast_runs` row): every canonical audience member with its phase (`holdout`, `test`, `remainder`, `all`), its
-- variant ('' for the remainder until the winner is known) and its send slot. Ids are the 16 bytes of the Ket ids
-- (`bcr_`, `jrn_`, `usr_`). Written once per run by the plan job (re-inserting a row replaces it); the send jobs page
-- it in sort-key order. Rows expire `retention_days` after planning.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.broadcast_recipients {on_cluster}
(
  env_id UUID, run_id UUID, journey_id UUID, user_id UUID,
  phase LowCardinality(String), variant LowCardinality(String),
  slot_at DateTime64(3, 'UTC'), planned_at DateTime64(3, 'UTC'), retention_days UInt16
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(planned_at)
ORDER BY (env_id, run_id, slot_at, user_id)
TTL toDateTime(least(planned_at + toIntervalDay(retention_days), toDateTime64(4294967295, 3, 'UTC')));
