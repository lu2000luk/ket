SELECT toString(monitor_id), toString(series_hash), toJSONString(labels), toUnixTimestamp64Milli(ts), value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples FINAL
WHERE env_id = {env:UUID} AND metric = {metric:String} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
ORDER BY monitor_id, series_hash, ts
LIMIT 1000000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796464800000
-- metric = "system.cpu.utilization"
-- res = 0
-- to = 1796468400000

