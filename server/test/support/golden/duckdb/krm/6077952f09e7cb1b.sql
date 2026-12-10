SELECT DISTINCT k FROM ket.krm_series CROSS JOIN unnest(mapKeys(labels)) AS _aj_k(k)
WHERE env_id = {env:UUID} AND last_seen >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND metric = {metric:String} AND monitor_id IN ({mon0:UUID})
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- since = 1796000000000

