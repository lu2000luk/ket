SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String} AND toFloat64OrNull(CASE WHEN json_extract_string(attrs, '$."severity_number"') != '' THEN json_extract_string(attrs, '$."severity_number"') ELSE CASE WHEN json_extract_string(attrs, '$."severity.number"') != '' THEN json_extract_string(attrs, '$."severity.number"') ELSE CASE WHEN json_extract_string(resource_attrs, '$."severity_number"') != '' THEN json_extract_string(resource_attrs, '$."severity_number"') ELSE json_extract_string(resource_attrs, '$."severity.number"') END END END) >= {p1:Float64}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = 17.0
-- to = 1793534400000

