SELECT name, any_value(kind), any_value(unit), max(monotonic), max(temporality)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64})
GROUP BY name ORDER BY name LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- to = 1793498400000

