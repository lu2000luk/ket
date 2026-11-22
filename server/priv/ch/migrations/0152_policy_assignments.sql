-- Policy assignments (05 §2.5, §8.6.2): one row per scored user per assignment run of a policy, written by
-- Ket.Policies.Assign in one INSERT … SELECT over user_behavior_vectors. changed = 1 marks the users whose
-- `$policy.<key>` User Store entry the run rewrote; since is when the user's current assignment began (hysteresis,
-- min_dwell_days). Rows of a run that did not complete (ts after policies.assigned_at) are ignored by readers.
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.policy_assignments {on_cluster}
(
  env_id        UUID,
  policy_id     UUID,
  model_version UInt32,
  ts            DateTime64(3, 'UTC'),
  user_id       UUID,
  assignment    Map(String, String),
  margin        Float32,
  sigma         Float32,
  cluster       UInt16,
  changed       UInt8,
  since         DateTime64(3, 'UTC')
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, policy_id, user_id, ts)
TTL toDateTime(ts) + INTERVAL 180 DAY;

-- 05 §7.1, §8.6.4: the policy model version that decided a policy-rule result (step 7p)
ALTER TABLE {database}.flag_exposures {on_cluster}
  ADD COLUMN IF NOT EXISTS policy_model SimpleAggregateFunction(max, UInt32);
