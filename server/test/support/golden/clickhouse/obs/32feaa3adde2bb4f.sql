SELECT toUnixTimestamp64Milli(ts), '', type, method, route, toString(status), source, error_code, model, provider, node, toString(request_id), trace_id, toString(duration_us), toString(bytes_in), toString(bytes_out), ip, user_agent, distinct_id, keep_reason
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
ORDER BY ts LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793526900000
-- rows = 50001
-- to = 1793534400000

