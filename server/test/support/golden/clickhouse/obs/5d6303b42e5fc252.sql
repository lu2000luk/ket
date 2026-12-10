SELECT metric, any(kind), any(unit)
FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen > fromUnixTimestamp64Milli({from:Int64}, 'UTC')
GROUP BY metric ORDER BY metric LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793487600000

