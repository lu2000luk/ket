SELECT intDiv(toUnixTimestamp64Milli(ts), 60000) AS minute, json_extract_string(attrs, '$."cloudflare.ZoneName"') AS zone,
  json_extract_string(attrs, '$."cloudflare.Action"') AS action, json_extract_string(attrs, '$."cloudflare.Source"') AS rule_source, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND source = 'cloudflare:logpush' AND event_name = 'cloudflare.firewall_events'
GROUP BY minute, zone, action, rule_source
ORDER BY minute, zone, action, rule_source
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

