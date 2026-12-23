SELECT json_extract_string(attrs, '$."cloudflare.script_name"') AS script, service_name, json_extract_string(attrs, '$."faas.cron"') AS cron,
  cast(source AS STRING) AS path,
  json_extract_string(attrs, '$."cloudflare.scheduled_time"') AS scheduled,
  ((cast(unix_timestamp(ts) * 1000 AS BIGINT)) DIV (60000)) AS minute, min(cast(unix_timestamp(ts) * 1000 AS BIGINT)) AS started
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND source IN ('cloudflare', 'cloudflare:logpush', 'cloudflare:tail') AND json_extract_string(attrs, '$."faas.cron"') != ''
GROUP BY script, service_name, cron, path, scheduled, minute
ORDER BY started DESC
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000


-- next statement
SELECT json_extract_string(attrs, '$."cloudflare.script_name"') AS script, service_name, json_extract_string(attrs, '$."faas.cron"') AS cron,
  cast(source AS STRING) AS path,
  json_extract_string(attrs, '$."cloudflare.scheduled_time"') AS scheduled,
  ((cast(unix_timestamp(ts) * 1000 AS BIGINT)) DIV (60000)) AS minute, min(cast(unix_timestamp(ts) * 1000 AS BIGINT)) AS started
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND source IN ('cloudflare', 'cloudflare:logpush', 'cloudflare:tail') AND json_extract_string(attrs, '$."faas.cron"') != ''
GROUP BY script, service_name, cron, path, scheduled, minute
ORDER BY started DESC
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

