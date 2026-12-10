SELECT count(*) AS n, 0 AS nb
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND cast(status AS STRING) = {p0:String}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "500"
-- to = 1793534400000

