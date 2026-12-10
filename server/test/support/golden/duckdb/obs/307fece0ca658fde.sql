SELECT metric, toString(monitor_id), toString(series_hash), mapKeys(labels), mapValues(labels),
       toUnixTimestamp64Milli(ts), kind, v_sum, v_count, v_last
FROM ket.krm_rollups
WHERE env_id = {env:UUID} AND metric IN {names:Array(String)} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND res = {res:UInt32} AND monitor_id IN {mons:Array(UUID)} AND regexp_matches(coalesce(mapValues(labels)[indexOf(mapKeys(labels), {m0:String})], ''), {m1:String})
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

