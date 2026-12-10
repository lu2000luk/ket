SELECT intDiv(toUnixTimestamp64Milli(ts) - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64} AS b, intDiv(severity_number + 3, 4) AS g, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND severity_number >= {sev:UInt8} AND service_name = {service:String} AND positionCaseInsensitiveUTF8(body, {q:String}) > 0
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

