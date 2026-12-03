SELECT DISTINCT service_name FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
  AND ts < from_millisecond({to:Int64}) AND service_name != ''
ORDER BY service_name LIMIT 200

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

