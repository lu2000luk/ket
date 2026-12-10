SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String} AND toFloat64OrNull(if(if(JSONType(attrs, 'severity_number') = 'String', JSONExtractString(attrs, 'severity_number'), JSONExtractRaw(attrs, 'severity_number')) != '', if(JSONType(attrs, 'severity_number') = 'String', JSONExtractString(attrs, 'severity_number'), JSONExtractRaw(attrs, 'severity_number')), if(if(JSONType(attrs, 'severity.number') = 'String', JSONExtractString(attrs, 'severity.number'), JSONExtractRaw(attrs, 'severity.number')) != '', if(JSONType(attrs, 'severity.number') = 'String', JSONExtractString(attrs, 'severity.number'), JSONExtractRaw(attrs, 'severity.number')), if(if(JSONType(resource_attrs, 'severity_number') = 'String', JSONExtractString(resource_attrs, 'severity_number'), JSONExtractRaw(resource_attrs, 'severity_number')) != '', if(JSONType(resource_attrs, 'severity_number') = 'String', JSONExtractString(resource_attrs, 'severity_number'), JSONExtractRaw(resource_attrs, 'severity_number')), if(JSONType(resource_attrs, 'severity.number') = 'String', JSONExtractString(resource_attrs, 'severity.number'), JSONExtractRaw(resource_attrs, 'severity.number')))))) >= {p1:Float64}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = 17.0
-- to = 1793534400000

