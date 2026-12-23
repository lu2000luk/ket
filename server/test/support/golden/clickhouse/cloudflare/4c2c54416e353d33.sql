SELECT JSONExtractString(attrs, 'cloudflare.script_name') AS script, service_name, JSONExtractString(attrs, 'faas.cron') AS cron,
  toString(source) AS path,
  if(JSONType(attrs, 'cloudflare.scheduled_time') = 'String', JSONExtractString(attrs, 'cloudflare.scheduled_time'), JSONExtractRaw(attrs, 'cloudflare.scheduled_time')) AS scheduled,
  intDiv(toUnixTimestamp64Milli(ts), 60000) AS minute, min(toUnixTimestamp64Milli(ts)) AS started
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source IN ('cloudflare', 'cloudflare:logpush', 'cloudflare:tail') AND JSONExtractString(attrs, 'faas.cron') != ''
GROUP BY script, service_name, cron, path, scheduled, minute
ORDER BY started DESC
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000


-- next statement
SELECT JSONExtractString(attrs, 'cloudflare.script_name') AS script, service_name, JSONExtractString(attrs, 'faas.cron') AS cron,
  toString(source) AS path,
  if(JSONType(attrs, 'cloudflare.scheduled_time') = 'String', JSONExtractString(attrs, 'cloudflare.scheduled_time'), JSONExtractRaw(attrs, 'cloudflare.scheduled_time')) AS scheduled,
  intDiv(toUnixTimestamp64Milli(ts), 60000) AS minute, min(toUnixTimestamp64Milli(ts)) AS started
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source IN ('cloudflare', 'cloudflare:logpush', 'cloudflare:tail') AND JSONExtractString(attrs, 'faas.cron') != ''
GROUP BY script, service_name, cron, path, scheduled, minute
ORDER BY started DESC
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

