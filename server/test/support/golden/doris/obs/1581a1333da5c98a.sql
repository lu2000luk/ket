SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64} - 1) DIV ({g:Int64})) + 1 AS b, CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END AS g0, count(*) AS n, sum(char_length(body)) AS nb
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND service_name = {p0:String}
GROUP BY b, g0
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793530800000
-- g = 3600000
-- p0 = "checkout"
-- rows = 200001
-- to = 1793534400000

