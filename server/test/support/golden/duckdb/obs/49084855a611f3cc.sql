SELECT count() AS n, 0 AS nb
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND toString(status) = {p0:String}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "500"
-- to = 1793534400000

