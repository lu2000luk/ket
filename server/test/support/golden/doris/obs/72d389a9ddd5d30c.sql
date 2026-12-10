SELECT DISTINCT type, method, route, cast(status AS STRING), source, error_code, model, provider, node
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND cast(status AS STRING) = {p0:String}
LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 1000
-- p0 = "500"
-- to = 1793534400000

