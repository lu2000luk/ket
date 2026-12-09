SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), '', event, json_extract_string(to_json(properties), '$."$source"'), lib, os, browser, device_type, country_code, distinct_id, cast(uuid AS STRING), to_json(properties)
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND event = {p0:String}
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "$pageview"
-- to = 1793534400000

