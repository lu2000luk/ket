SELECT DISTINCT event, json_extract_string(to_json(properties), '$."$source"'), lib, os, browser, device_type, country_code
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 1000
-- to = 1793534400000

