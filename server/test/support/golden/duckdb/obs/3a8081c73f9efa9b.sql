SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND CASE WHEN json_extract_string(attrs, '$."deployment_environment"') != '' THEN json_extract_string(attrs, '$."deployment_environment"') ELSE CASE WHEN json_extract_string(attrs, '$."deployment.environment"') != '' THEN json_extract_string(attrs, '$."deployment.environment"') ELSE CASE WHEN json_extract_string(resource_attrs, '$."deployment_environment"') != '' THEN json_extract_string(resource_attrs, '$."deployment_environment"') ELSE json_extract_string(resource_attrs, '$."deployment.environment"') END END END = {p0:String}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "production"
-- to = 1793534400000

