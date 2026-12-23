SELECT 'spans' AS path, json_extract_string(attrs, '$."cloudflare.script_name"') AS script, service_name, count() AS n
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source = 'cloudflare' AND json_extract_string(attrs, '$."cloudflare.outcome"') = 'exception'
GROUP BY script, service_name
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000


-- next statement
SELECT toString(source) AS path, json_extract_string(attrs, '$."cloudflare.script_name"') AS script, service_name, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND ((source IN ('cloudflare:logpush', 'cloudflare:tail') AND event_name = 'exception')
    OR (source = 'cloudflare' AND json_extract_string(attrs, '$."$cloudflare.$metadata.type"') = 'cf-worker-event'
      AND json_extract_string(attrs, '$."cloudflare.outcome"') = 'exception'))
GROUP BY path, script, service_name
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

