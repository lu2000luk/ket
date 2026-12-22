SELECT service_name, toString(time_ns), toUnixTimestamp64Milli(observed_ts), severity_number, severity_text, body,
       event_name, trace_id, span_id, attrs, dropped,
       resource_attrs, scope_name, flags, source, toString(integration_id)
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 200
-- to = 1793528100000

