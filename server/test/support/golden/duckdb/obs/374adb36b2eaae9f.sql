SELECT toUnixTimestamp64Milli(ts), '', type, method, route, toString(status), source, error_code, model, provider, node, toString(request_id), trace_id, toString(duration_us), toString(bytes_in), toString(bytes_out), ip, user_agent, distinct_id, keep_reason
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND toString(status) = {p0:String} AND method = {p1:String}
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- p0 = "500"
-- p1 = "POST"
-- to = 1793534400000

