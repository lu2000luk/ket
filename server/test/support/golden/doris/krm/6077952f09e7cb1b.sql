SELECT DISTINCT k FROM ket.krm_series LATERAL VIEW explode(map_keys(labels)) t_k AS k
WHERE env_id = {env:UUID} AND last_seen >= from_millisecond({since:Int64}) AND metric = {metric:String} AND monitor_id IN ({mon0:UUID})
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- since = 1796000000000

