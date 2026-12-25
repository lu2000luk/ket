SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT)) DIV (60000)) AS minute, json_extract_string(attrs, '$."cloudflare.ZoneName"') AS zone,
  json_extract_string(attrs, '$."cloudflare.Action"') AS action, json_extract_string(attrs, '$."cloudflare.Source"') AS rule_source, count(*) AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND source = 'cloudflare:logpush' AND event_name = 'cloudflare.firewall_events'
GROUP BY minute, zone, action, rule_source
ORDER BY minute, zone, action, rule_source
LIMIT 10000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1797760800000
-- to = 1797847200000

