SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND if(if(JSONType(attrs, 'deployment_environment') = 'String', JSONExtractString(attrs, 'deployment_environment'), JSONExtractRaw(attrs, 'deployment_environment')) != '', if(JSONType(attrs, 'deployment_environment') = 'String', JSONExtractString(attrs, 'deployment_environment'), JSONExtractRaw(attrs, 'deployment_environment')), if(if(JSONType(attrs, 'deployment.environment') = 'String', JSONExtractString(attrs, 'deployment.environment'), JSONExtractRaw(attrs, 'deployment.environment')) != '', if(JSONType(attrs, 'deployment.environment') = 'String', JSONExtractString(attrs, 'deployment.environment'), JSONExtractRaw(attrs, 'deployment.environment')), if(if(JSONType(resource_attrs, 'deployment_environment') = 'String', JSONExtractString(resource_attrs, 'deployment_environment'), JSONExtractRaw(resource_attrs, 'deployment_environment')) != '', if(JSONType(resource_attrs, 'deployment_environment') = 'String', JSONExtractString(resource_attrs, 'deployment_environment'), JSONExtractRaw(resource_attrs, 'deployment_environment')), if(JSONType(resource_attrs, 'deployment.environment') = 'String', JSONExtractString(resource_attrs, 'deployment.environment'), JSONExtractRaw(resource_attrs, 'deployment.environment'))))) = {p0:String}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "production"
-- to = 1793534400000

