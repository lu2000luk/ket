SELECT toUnixTimestamp64Milli(ts), toString(time_ns), service_name, severity_number, severity_text, trace_id, event_name, source, resource_attrs, attrs, body
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String} AND ((multiIf(severity_number BETWEEN 1 AND 4, 'trace', severity_number BETWEEN 5 AND 8, 'debug', severity_number BETWEEN 9 AND 12, 'info', severity_number BETWEEN 13 AND 16, 'warn', severity_number BETWEEN 17 AND 20, 'error', severity_number BETWEEN 21 AND 24, 'fatal', severity_text = '', 'unspecified', lowerUTF8(severity_text)) = {p1:String} OR multiIf(severity_number BETWEEN 1 AND 4, 'trace', severity_number BETWEEN 5 AND 8, 'debug', severity_number BETWEEN 9 AND 12, 'info', severity_number BETWEEN 13 AND 16, 'warn', severity_number BETWEEN 17 AND 20, 'error', severity_number BETWEEN 21 AND 24, 'fatal', severity_text = '', 'unspecified', lowerUTF8(severity_text)) = {p2:String}) AND match(if(if(JSONType(attrs, 'order_id') = 'String', JSONExtractString(attrs, 'order_id'), JSONExtractRaw(attrs, 'order_id')) != '', if(JSONType(attrs, 'order_id') = 'String', JSONExtractString(attrs, 'order_id'), JSONExtractRaw(attrs, 'order_id')), if(if(JSONType(attrs, 'order.id') = 'String', JSONExtractString(attrs, 'order.id'), JSONExtractRaw(attrs, 'order.id')) != '', if(JSONType(attrs, 'order.id') = 'String', JSONExtractString(attrs, 'order.id'), JSONExtractRaw(attrs, 'order.id')), if(if(JSONType(resource_attrs, 'order_id') = 'String', JSONExtractString(resource_attrs, 'order_id'), JSONExtractRaw(resource_attrs, 'order_id')) != '', if(JSONType(resource_attrs, 'order_id') = 'String', JSONExtractString(resource_attrs, 'order_id'), JSONExtractRaw(resource_attrs, 'order_id')), if(JSONType(resource_attrs, 'order.id') = 'String', JSONExtractString(resource_attrs, 'order.id'), JSONExtractRaw(resource_attrs, 'order.id'))))), {p3:String}))
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "checkout"
-- p1 = "error"
-- p2 = "warn"
-- p3 = "^(?:12.*)$"
-- to = 1793534400000

