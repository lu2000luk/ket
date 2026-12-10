SELECT DISTINCT k FROM ket.otel_metrics LATERAL VIEW explode(map_keys(attrs)) t_k AS k
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND name IN {names:Array(String)}
ORDER BY k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- names = ["http.server.requests", "gc.pause"]
-- to = 1793498400000

