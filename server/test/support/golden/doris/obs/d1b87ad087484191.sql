SELECT cast(uuid AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), event, distinct_id, cast(session_id AS STRING), json_extract_string(to_json(properties), '$."$source"'), lib, os, browser, device_type, country_code, url, pathname, to_json(properties), cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(uuid AS STRING)
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q1:Int64}) AND json_extract_string(to_json(properties), '$."plan"') = {q0:String}
ORDER BY cast(unix_timestamp(ts) * 1000 AS BIGINT) DESC, cast(uuid AS STRING) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "pro"
-- q1 = 1790899200000


-- next statement
SELECT count(*) FROM (SELECT 1 AS one FROM ket.events
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q1:Int64}) AND json_extract_string(to_json(properties), '$."plan"') = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "pro"
-- q1 = 1790899200000

