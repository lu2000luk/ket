SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), '', type, method, route, cast(status AS STRING), source, error_code, model, provider, node, cast(request_id AS STRING), trace_id, cast(duration_us AS STRING), cast(bytes_in AS STRING), cast(bytes_out AS STRING), ip, user_agent, distinct_id, keep_reason
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND cast(status AS STRING) = {p0:String} AND method = {p1:String}
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "500"
-- p1 = "POST"
-- to = 1793534400000

