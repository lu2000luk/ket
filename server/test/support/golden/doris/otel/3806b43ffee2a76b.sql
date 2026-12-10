SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64}) DIV ({step:Int64})) * {step:Int64} + {from:Int64} AS b, service_name AS g, count(*) AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY b, g
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- rows = 20000
-- step = 60000
-- to = 1793534400000

