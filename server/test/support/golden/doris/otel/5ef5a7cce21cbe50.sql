SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64}) DIV ({step:Int64})) * {step:Int64} + {from:Int64} AS b, ((severity_number + 3) DIV (4)) AS g, count(*) AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND severity_number >= {sev:UInt8} AND service_name = {service:String} AND locate(lower({q:String}), lower(body)) > 0
GROUP BY b, g
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- q = "order"
-- rows = 20000
-- service = "checkout"
-- sev = 13
-- step = 300000
-- to = 1793534400000

