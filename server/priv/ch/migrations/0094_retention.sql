-- 06 §5.5 retention (#94): the object_refs registry PurgeObjects reads, and TTLs for tables that carried a
-- retention_days column without one (sessions and flag_exposures follow the env's events / flag_exposures policy).

-- 06 §2.12.1 0063_object_refs.sql (as built: 0094): shared by crashes, feedback, replay and exports.
-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id,app_user_id,anonymous_id mode=delete_objects_then_rows
CREATE TABLE IF NOT EXISTS {database}.object_refs {on_cluster}
(
  env_id         UUID,
  kind           LowCardinality(String),
  ts             DateTime64(3, 'UTC'),
  key            String,
  size           UInt64,
  owner_id       UUID,
  user_id        UUID,
  app_user_id    String,
  anonymous_id   String,
  encrypted_kid  LowCardinality(String),
  retention_days UInt16
)
ENGINE = {engine}MergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, kind, ts, key)
TTL toDateTime(ts) + toIntervalDay(retention_days + 7);

ALTER TABLE {database}.sessions {on_cluster}
  MODIFY TTL toDateTime(end_ts) + toIntervalDay(retention_days);

ALTER TABLE {database}.flag_exposures {on_cluster}
  MODIFY TTL day + toIntervalDay(retention_days);
