SELECT toString(env_id), toString(monitor_id), metric, toString(series_hash), toUnixTimestamp64Milli(ts),
       toJSONString(labels), kind, value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples FINAL
WHERE ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND env_id = {env:UUID} AND monitor_id = {mon:UUID}
ORDER BY env_id, monitor_id, metric, series_hash, ts
LIMIT 50000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796443200000
-- mon = "00000000-0000-0000-0000-000000000003"
-- src = 0
-- to = 1796464800000

