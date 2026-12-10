SELECT metric, toString(monitor_id), toString(series_hash), argMax(toJSONString(labels), ts),
       toUnixTimestamp64Milli(max(ts)), argMax(value, ts)
FROM ket.krm_samples FINAL
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND indexOf(mapKeys(labels), {lk:String}) > 0
GROUP BY metric, monitor_id, series_hash
ORDER BY metric, monitor_id, series_hash
LIMIT 200000

-- env = "00000000-0000-0000-0000-000000000001"
-- lk = "runtime"
-- since = 1796000000000

