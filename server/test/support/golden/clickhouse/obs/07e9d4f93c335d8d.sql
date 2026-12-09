SELECT count() AS n, sum(lengthUTF8(body)) AS nb
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- to = 1793534400000

