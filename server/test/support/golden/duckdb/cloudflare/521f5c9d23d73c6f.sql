SELECT json_extract_string(resource_attrs, '$."ket.cf.destination"') AS destination, count() AS n
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source IN ('cloudflare', 'cloudflare:tail')
GROUP BY destination
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000


-- next statement
SELECT json_extract_string(resource_attrs, '$."ket.cf.destination"') AS destination, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source IN ('cloudflare', 'cloudflare:tail')
GROUP BY destination
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

