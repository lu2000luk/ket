SELECT DISTINCT name, k FROM ket.otel_metrics LATERAL VIEW explode(map_keys(attrs)) _ket_lv1 AS k WHERE env_id = {env:UUID} AND ts >= from_millisecond({since:Int64})
ORDER BY name, k LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- since = 1793527200000

