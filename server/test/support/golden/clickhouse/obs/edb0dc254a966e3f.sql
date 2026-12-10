SELECT name, any(kind), any(unit), max(monotonic), max(temporality)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY name ORDER BY name LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- to = 1793498400000

