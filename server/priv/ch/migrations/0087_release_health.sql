-- 06 §2.7.4, §2.12.1 (#87): release health. One row per session update from the `session` / `sessions` /
-- `ket.session` envelope items (Ket.Crashes.Sessions); the status enum is ordered so that max(status) is the worst.
-- ReplacingMergeTree: an SDK retry of the same (session, seq) collapses.

-- ket:sql_exposed: false
-- ket:dsr subject_columns=user_id mode=delete
CREATE TABLE IF NOT EXISTS {database}.release_sessions {on_cluster}
(
  env_id UUID, release LowCardinality(String), ts DateTime64(3, 'UTC'), session_id UUID, client_id UUID,
  user_id UUID,
  status Enum8('ok' = 1, 'exited' = 2, 'errored' = 3, 'abnormal' = 4, 'crashed' = 5),
  seq UInt32, errors UInt16, duration_ms UInt32, retention_days UInt16
)
ENGINE = {engine}ReplacingMergeTree
PARTITION BY toYYYYMM(ts)
ORDER BY (env_id, release, toDate(ts), session_id, seq)
TTL toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS non_replicated_deduplication_window = 1000;

-- Daily sketches per (env, release, client): crash-free sessions and users read from here (approximate, "≈").
-- ket:sql_exposed: false
-- ket:dsr exempt=aggregate (uniq sketches only; no raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.release_health_daily {on_cluster}
(
  env_id UUID, release LowCardinality(String), client_id UUID, day Date,
  sessions AggregateFunction(uniq, UUID),
  errored AggregateFunction(uniq, UUID),
  abnormal AggregateFunction(uniq, UUID),
  crashed AggregateFunction(uniq, UUID),
  users AggregateFunction(uniq, UUID),
  crashed_users AggregateFunction(uniq, UUID),
  retention_days SimpleAggregateFunction(max, UInt16)
)
ENGINE = {engine}AggregatingMergeTree
PARTITION BY toYYYYMM(day)
ORDER BY (env_id, release, client_id, day)
TTL day + toIntervalDay(retention_days);

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.release_health_daily_mv {on_cluster} TO {database}.release_health_daily AS
SELECT env_id, release, client_id, toDate(ts) AS day,
       uniqState(session_id) AS sessions,
       uniqStateIf(session_id, toInt8(status) >= 3) AS errored,
       uniqStateIf(session_id, toInt8(status) = 4) AS abnormal,
       uniqStateIf(session_id, toInt8(status) = 5) AS crashed,
       uniqStateIf(user_id, user_id != toUUID('00000000-0000-0000-0000-000000000000')) AS users,
       uniqStateIf(user_id, toInt8(status) = 5 AND user_id != toUUID('00000000-0000-0000-0000-000000000000'))
         AS crashed_users,
       max(retention_days) AS retention_days
FROM {database}.release_sessions
GROUP BY env_id, release, client_id, day;
