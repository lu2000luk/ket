SELECT DISTINCT k FROM ket.otel_metrics CROSS JOIN unnest(mapKeys(attrs)) AS _aj_k(k)
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND name IN {names:Array(String)}
ORDER BY k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- names = ["http.server.requests", "gc.pause"]
-- to = 1793498400000

