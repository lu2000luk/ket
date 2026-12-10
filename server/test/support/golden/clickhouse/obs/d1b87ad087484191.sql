SELECT toString(uuid), toUnixTimestamp64Milli(ts), event, distinct_id, toString(session_id), if(JSONType(toJSONString(properties), '$source') = 'String', JSONExtractString(toJSONString(properties), '$source'), JSONExtractRaw(toJSONString(properties), '$source')), lib, os, browser, device_type, country_code, url, pathname, toJSONString(properties), toUnixTimestamp64Milli(ts), toString(uuid)
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND if(JSONType(toJSONString(properties), 'plan') = 'String', JSONExtractString(toJSONString(properties), 'plan'), JSONExtractRaw(toJSONString(properties), 'plan')) = {q0:String}
ORDER BY toUnixTimestamp64Milli(ts) DESC, toString(uuid) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "pro"
-- q1 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND if(JSONType(toJSONString(properties), 'plan') = 'String', JSONExtractString(toJSONString(properties), 'plan'), JSONExtractRaw(toJSONString(properties), 'plan')) = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "pro"
-- q1 = 1790899200000

