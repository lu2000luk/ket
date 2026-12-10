SELECT ((cast(unix_timestamp(sp.ts) * 1000 AS BIGINT) - {from:Int64}) DIV ({step:Int64})) * {step:Int64} + {from:Int64} AS b, sp.service_name AS g0,
       count(*) AS n
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64}) AND (sp.status_code = {p0:Int64})
GROUP BY b, g0
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = 2
-- rows = 50001
-- step = 60000
-- to = 1793534400000

