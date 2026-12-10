SELECT resolved_model AS g0, countIf(latency_ms IS NOT NULL) AS v, sum(latency_ms) AS s, countIf(latency_ms <= {b0:Float64}) AS b0, countIf(latency_ms <= {b1:Float64}) AS b1, countIf(latency_ms <= {b2:Float64}) AS b2, countIf(latency_ms <= {b3:Float64}) AS b3, countIf(latency_ms <= {b4:Float64}) AS b4, countIf(latency_ms <= {b5:Float64}) AS b5, countIf(latency_ms <= {b6:Float64}) AS b6, countIf(latency_ms <= {b7:Float64}) AS b7, countIf(latency_ms <= {b8:Float64}) AS b8, countIf(latency_ms <= {b9:Float64}) AS b9, countIf(latency_ms <= {b10:Float64}) AS b10
FROM ket.ai_requests
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY g0
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- b0 = 5.0
-- b1 = 10.0
-- b10 = 10000.0
-- b2 = 25.0
-- b3 = 50.0
-- b4 = 100.0
-- b5 = 250.0
-- b6 = 500.0
-- b7 = 1000.0
-- b8 = 2500.0
-- b9 = 5000.0
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

