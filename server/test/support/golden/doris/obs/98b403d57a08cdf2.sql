SELECT ((cast(unix_timestamp(sp.ts) * 1000 AS BIGINT) - {from:Int64}) DIV ({step:Int64})) * {step:Int64} + {from:Int64} AS b, json_extract_string(sp.attrs, '$."http.request.method"') AS g0, floor(log2(greatest(sp.duration_ns, 1))) AS h,
       count(*) AS n
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64})
GROUP BY b, g0, h
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- rows = 50001
-- step = 60000
-- to = 1793534400000

