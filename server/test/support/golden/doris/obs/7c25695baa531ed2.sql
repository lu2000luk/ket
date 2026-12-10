SELECT DISTINCT k FROM ket.krm_series LATERAL VIEW explode(map_keys(labels)) t_k AS k
WHERE env_id = {env:UUID} AND last_seen > from_millisecond({from:Int64}) AND metric IN {names:Array(String)}
ORDER BY k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793487600000
-- names = ["system.cpu.utilization"]

