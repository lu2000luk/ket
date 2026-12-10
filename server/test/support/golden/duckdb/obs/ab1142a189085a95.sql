SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {p0:String} AND (strpos(body, {p1:String}) > 0 OR strpos(body, {p2:String}) > 0)
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "error"
-- p1 = "card"
-- p2 = "payment"
-- to = 1793534400000

