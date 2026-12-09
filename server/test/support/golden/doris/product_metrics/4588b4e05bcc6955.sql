SELECT resolved_model AS g0, coalesce(sum(CASE WHEN latency_ms IS NOT NULL THEN 1 ELSE 0 END), 0) AS v, sum(latency_ms) AS s, coalesce(sum(CASE WHEN latency_ms <= {b0:Float64} THEN 1 ELSE 0 END), 0) AS b0, coalesce(sum(CASE WHEN latency_ms <= {b1:Float64} THEN 1 ELSE 0 END), 0) AS b1, coalesce(sum(CASE WHEN latency_ms <= {b2:Float64} THEN 1 ELSE 0 END), 0) AS b2, coalesce(sum(CASE WHEN latency_ms <= {b3:Float64} THEN 1 ELSE 0 END), 0) AS b3, coalesce(sum(CASE WHEN latency_ms <= {b4:Float64} THEN 1 ELSE 0 END), 0) AS b4, coalesce(sum(CASE WHEN latency_ms <= {b5:Float64} THEN 1 ELSE 0 END), 0) AS b5, coalesce(sum(CASE WHEN latency_ms <= {b6:Float64} THEN 1 ELSE 0 END), 0) AS b6, coalesce(sum(CASE WHEN latency_ms <= {b7:Float64} THEN 1 ELSE 0 END), 0) AS b7, coalesce(sum(CASE WHEN latency_ms <= {b8:Float64} THEN 1 ELSE 0 END), 0) AS b8, coalesce(sum(CASE WHEN latency_ms <= {b9:Float64} THEN 1 ELSE 0 END), 0) AS b9, coalesce(sum(CASE WHEN latency_ms <= {b10:Float64} THEN 1 ELSE 0 END), 0) AS b10
FROM ket.ai_requests
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0
HAVING count(*) > 0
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

