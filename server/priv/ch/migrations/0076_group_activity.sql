-- 02 §7.3 [added]: per-group activity (first/last seen, events, pre-merge users sketch) from the group_0..4 columns
-- of human events, for `groups.list` (sorted by last seen) and lifecycle by group (first seen per group).

-- ket:sql_exposed: false
-- ket:dsr exempt=group-data (keyed by group; the users column is a uniq sketch without raw identifiers)
CREATE TABLE IF NOT EXISTS {database}.group_activity {on_cluster}
(
  env_id UUID, group_type_index UInt8, group_key String,
  first_seen SimpleAggregateFunction(min, DateTime64(3, 'UTC')),
  last_seen SimpleAggregateFunction(max, DateTime64(3, 'UTC')),
  event_count SimpleAggregateFunction(sum, UInt64),
  users AggregateFunction(uniq, UUID)
)
ENGINE = {engine}AggregatingMergeTree
ORDER BY (env_id, group_type_index, group_key);

-- Backfill, before the MV so nothing counts twice, and only into an empty table so a re-run is a no-op.
-- shortcut: reads this node's events only (all of them on a single node, one shard on a cluster), and events
-- inserted between this statement and the MV are missed; run per shard if a cluster ever needs it.
INSERT INTO {database}.group_activity
SELECT e.env_id, g.1, g.2, min(e.ts), max(e.ts), count(), uniqState(e.user_id)
FROM {database}.events AS e
ARRAY JOIN arrayFilter(x -> x.2 != '', [(toUInt8(0), e.group_0), (toUInt8(1), e.group_1), (toUInt8(2), e.group_2),
                                        (toUInt8(3), e.group_3), (toUInt8(4), e.group_4)]) AS g
WHERE e.is_bot = 0 AND (SELECT count() FROM {database}.group_activity) = 0
GROUP BY e.env_id, g.1, g.2;

CREATE MATERIALIZED VIEW IF NOT EXISTS {database}.group_activity_mv {on_cluster} TO {database}.group_activity AS
SELECT e.env_id AS env_id, g.1 AS group_type_index, g.2 AS group_key,
       min(e.ts) AS first_seen, max(e.ts) AS last_seen, count() AS event_count, uniqState(e.user_id) AS users
FROM {database}.events AS e
ARRAY JOIN arrayFilter(x -> x.2 != '', [(toUInt8(0), e.group_0), (toUInt8(1), e.group_1), (toUInt8(2), e.group_2),
                                        (toUInt8(3), e.group_3), (toUInt8(4), e.group_4)]) AS g
WHERE e.is_bot = 0
GROUP BY env_id, group_type_index, group_key;
