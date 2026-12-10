SELECT toString(monitor_id), toString(series_hash), toJSONString(labels), toUnixTimestamp64Milli(ts), value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples FINAL
WHERE env_id = {env:UUID} AND metric = {metric:String} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND monitor_id IN ({mon0:UUID}, {mon1:UUID}) AND coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk0:String})], '') = {lv0:String} AND coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk1:String})], '') = {lv1:String}
ORDER BY monitor_id, series_hash, ts
LIMIT 1000000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796464800000
-- lk0 = "state"
-- lk1 = "cpu"
-- lv0 = "user"
-- lv1 = "total"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- mon1 = "00000000-0000-0000-0000-000000000003"
-- res = 0
-- to = 1796468400000

