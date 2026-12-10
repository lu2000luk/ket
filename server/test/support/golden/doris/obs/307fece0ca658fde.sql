SELECT metric, cast(monitor_id AS STRING), cast(series_hash AS STRING), map_keys(labels), map_values(labels),
       cast(unix_timestamp(ts) * 1000 AS BIGINT), kind, v_sum, v_count, v_last
FROM ket.krm_rollups
WHERE env_id = {env:UUID} AND metric IN {names:Array(String)} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND res = {res:UInt32} AND monitor_id IN {mons:Array(UUID)} AND regexp(coalesce(map_values(labels)[array_position(map_keys(labels), {m0:String})], ''), {m1:String})
ORDER BY metric, monitor_id, series_hash, ts LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- m0 = "team"
-- m1 = "^(?s:co.*)$"
-- mons = ["00000000-0000-0000-0000-00000000000a"]
-- names = ["system.network.io"]
-- res = 86400
-- rows = 1000001
-- to = 1793498400000

