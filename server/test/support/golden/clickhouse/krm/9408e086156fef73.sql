SELECT toString(monitor_id), toString(series_hash), toJSONString(labels), toUnixTimestamp64Milli(ts), v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, toJSONString(hist), hist_offset
FROM ket.krm_rollups FINAL
WHERE env_id = {env:UUID} AND metric = {metric:String} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND monitor_id = {mon:UUID} AND res = {res:UInt32}
ORDER BY monitor_id, series_hash, ts
LIMIT 1000000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796464800000
-- metric = "system.cpu.utilization"
-- mon = "00000000-0000-0000-0000-000000000002"
-- res = 3600
-- to = 1796468400000

