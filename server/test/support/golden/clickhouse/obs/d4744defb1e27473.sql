SELECT toUnixTimestamp64Milli(ts), '', event, if(JSONType(toJSONString(properties), '$source') = 'String', JSONExtractString(toJSONString(properties), '$source'), JSONExtractRaw(toJSONString(properties), '$source')), lib, os, browser, device_type, country_code, distinct_id, toString(uuid), toJSONString(properties)
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND if(JSONType(toJSONString(properties), '$source') = 'String', JSONExtractString(toJSONString(properties), '$source'), JSONExtractRaw(toJSONString(properties), '$source')) = {p0:String}
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 50001
-- p0 = "web"
-- to = 1793534400000

