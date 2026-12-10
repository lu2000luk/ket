SELECT DISTINCT k FROM ket.krm_series CROSS JOIN unnest(mapKeys(labels)) AS _aj_k(k)
WHERE env_id = {env:UUID} AND last_seen > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND metric IN {names:Array(String)}
ORDER BY k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793487600000
-- names = ["system.cpu.utilization"]

