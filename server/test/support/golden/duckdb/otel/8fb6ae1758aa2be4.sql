SELECT DISTINCT name, k FROM ket.otel_metrics ARRAY JOIN mapKeys(attrs) AS k
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC')
ORDER BY name, k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- since = 1793527200000

