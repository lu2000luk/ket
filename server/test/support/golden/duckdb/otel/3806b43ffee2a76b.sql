SELECT intDiv(toUnixTimestamp64Milli(ts) - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64} AS b, service_name AS g, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY b, g
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- rows = 20000
-- step = 60000
-- to = 1793534400000

