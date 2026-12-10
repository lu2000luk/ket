SELECT toString(env_id), toString(monitor_id), metric, toString(series_hash), toUnixTimestamp64Milli(ts),
       toJSONString(labels), kind, v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, approx, toJSONString(hist), hist_offset
FROM ket.krm_rollups
WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND (env_id > {c_env:UUID} OR (env_id = {c_env:UUID} AND (monitor_id > {c_mon:UUID} OR (monitor_id = {c_mon:UUID} AND (metric > {c_metric:String} OR (metric = {c_metric:String} AND (series_hash > {c_hash:UInt64} OR (series_hash = {c_hash:UInt64} AND ts > fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'))))))))) AND res = {src:UInt32}
ORDER BY env_id, monitor_id, metric, series_hash, ts
LIMIT 50000

-- c_env = "00000000-0000-0000-0000-000000000001"
-- c_hash = 42
-- c_metric = "m"
-- c_mon = "00000000-0000-0000-0000-000000000002"
-- c_ts = 1796464800000
-- from = 1796464800000
-- src = 60
-- to = 1796468400000

