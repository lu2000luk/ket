SELECT metric, toString(monitor_id), toString(series_hash), mapKeys(labels), mapValues(labels)
FROM ket.krm_series FINAL
WHERE env_id = {env:UUID} AND last_seen > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND metric IN {names:Array(String)} AND monitor_id IN {mons:Array(UUID)} AND coalesce(mapValues(labels)[indexOf(mapKeys(labels), {m0:String})], '') = {m1:String}
ORDER BY metric, series_hash LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793487600000
-- m0 = "team"
-- m1 = "core"
-- mons = ["00000000-0000-0000-0000-00000000000a"]
-- names = ["system.cpu.utilization"]
-- rows = 10001

