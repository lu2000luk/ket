SELECT toString(monitor_id), toString(series_hash), metric, toJSONString(labels), kind, unit,
       toUnixTimestamp64Milli(first_seen), toUnixTimestamp64Milli(last_seen)
FROM ket.krm_series FINAL
WHERE env_id = {env:UUID} AND last_seen >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND metric = {metric:String} AND monitor_id IN ({mon0:UUID}) AND coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk0:String})], '') = {lv0:String} AND (monitor_id > {cm:UUID} OR (monitor_id = {cm:UUID} AND series_hash > {ch:UInt64}))
ORDER BY monitor_id, series_hash LIMIT {limit:UInt32}

-- ch = 42
-- cm = "00000000-0000-0000-0000-000000000002"
-- env = "00000000-0000-0000-0000-000000000001"
-- limit = 101
-- lk0 = "state"
-- lv0 = "user"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- since = 1796000000000

