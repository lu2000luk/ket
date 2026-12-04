SELECT toUnixTimestamp64Milli(ts), toString(time_ns), severity_number, severity_text, body, event_name,
       service_name, trace_id, span_id, scope_name, attrs, resource_attrs, toString(user_id), distinct_id
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- to = 1793534400000

