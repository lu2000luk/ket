-- Behavior vectors (02 §9.6, R-16): one row per (env, behavior space, canonical user), written by
-- Ket.Behavior.Jobs.Compute (nightly full, hourly incremental). vec has the space's model dims (D, or the PCA dims);
-- cluster is 1-based (0 when clusters are off). A newer run replaces the user's row (version = microsecond clock).
-- ket:sql_exposed: true
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.user_behavior_vectors {on_cluster}
(
  env_id        UUID,
  space_id      UUID,
  model_version UInt32,
  window_end    Date,
  user_id       UUID,
  vec           Array(Float32),
  cluster       UInt16,
  version       UInt64
)
ENGINE = {engine}ReplacingMergeTree(version)
ORDER BY (env_id, space_id, user_id)
TTL window_end + INTERVAL 90 DAY;
