SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(time_ns AS STRING), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name = {p0:String} AND if(json_extract_string(attrs, '$."order_id"') != '', json_extract_string(attrs, '$."order_id"'), if(json_extract_string(attrs, '$."order.id"') != '', json_extract_string(attrs, '$."order.id"'), if(json_extract_string(resource_attrs, '$."order_id"') != '', json_extract_string(resource_attrs, '$."order_id"'), json_extract_string(resource_attrs, '$."order.id"')))) = {p1:String}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = "1234"
-- to = 1793534400000

