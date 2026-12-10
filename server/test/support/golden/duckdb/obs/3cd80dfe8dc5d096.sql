SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String} AND CASE WHEN json_extract_string(attrs, '$."order_id"') != '' THEN json_extract_string(attrs, '$."order_id"') ELSE CASE WHEN json_extract_string(attrs, '$."order.id"') != '' THEN json_extract_string(attrs, '$."order.id"') ELSE CASE WHEN json_extract_string(resource_attrs, '$."order_id"') != '' THEN json_extract_string(resource_attrs, '$."order_id"') ELSE json_extract_string(resource_attrs, '$."order.id"') END END END = {p1:String}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = "1234"
-- to = 1793534400000

