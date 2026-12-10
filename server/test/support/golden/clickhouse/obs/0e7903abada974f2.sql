SELECT v FROM (
  SELECT DISTINCT if(if(JSONType(attrs, 'order_id') = 'String', JSONExtractString(attrs, 'order_id'), JSONExtractRaw(attrs, 'order_id')) != '', if(JSONType(attrs, 'order_id') = 'String', JSONExtractString(attrs, 'order_id'), JSONExtractRaw(attrs, 'order_id')), if(if(JSONType(attrs, 'order.id') = 'String', JSONExtractString(attrs, 'order.id'), JSONExtractRaw(attrs, 'order.id')) != '', if(JSONType(attrs, 'order.id') = 'String', JSONExtractString(attrs, 'order.id'), JSONExtractRaw(attrs, 'order.id')), if(if(JSONType(resource_attrs, 'order_id') = 'String', JSONExtractString(resource_attrs, 'order_id'), JSONExtractRaw(resource_attrs, 'order_id')) != '', if(JSONType(resource_attrs, 'order_id') = 'String', JSONExtractString(resource_attrs, 'order_id'), JSONExtractRaw(resource_attrs, 'order_id')), if(JSONType(resource_attrs, 'order.id') = 'String', JSONExtractString(resource_attrs, 'order.id'), JSONExtractRaw(resource_attrs, 'order.id'))))) AS v
  FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String}
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- to = 1793534400000

