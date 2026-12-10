SELECT metric, cast(monitor_id AS STRING), cast(series_hash AS STRING), map_keys(labels), map_values(labels)
FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen > from_millisecond({from:Int64}) AND metric IN {names:Array(String)} AND monitor_id IN {mons:Array(UUID)} AND coalesce(map_values(labels)[array_position(map_keys(labels), {m0:String})], '') = {m1:String}
ORDER BY metric, series_hash LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793487600000
-- m0 = "team"
-- m1 = "core"
-- mons = ["00000000-0000-0000-0000-00000000000a"]
-- names = ["system.cpu.utilization"]
-- rows = 10001

