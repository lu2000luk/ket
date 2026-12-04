SELECT DISTINCT service_name FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
  AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name != ''
ORDER BY service_name LIMIT 200

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

