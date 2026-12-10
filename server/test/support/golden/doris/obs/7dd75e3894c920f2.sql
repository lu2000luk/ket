SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(time_ns AS STRING), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name = {p0:String} AND cast(if(json_extract_string(attrs, '$."severity_number"') != '', json_extract_string(attrs, '$."severity_number"'), if(json_extract_string(attrs, '$."severity.number"') != '', json_extract_string(attrs, '$."severity.number"'), if(json_extract_string(resource_attrs, '$."severity_number"') != '', json_extract_string(resource_attrs, '$."severity_number"'), json_extract_string(resource_attrs, '$."severity.number"')))) AS DOUBLE) >= {p1:Float64}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = 17.0
-- to = 1793534400000

