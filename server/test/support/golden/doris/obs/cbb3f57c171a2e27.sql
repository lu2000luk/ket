SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64} - 1) DIV ({g:Int64})) + 1 AS b, service_name AS g0, severity_number AS g1, severity_text AS g2, trace_id AS g3, event_name AS g4, source AS g5, resource_attrs AS g6, attrs AS g7, count(*) AS n, sum(char_length(body)) AS nb
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {p0:String}
GROUP BY b, g0, g1, g2, g3, g4, g5, g6, g7
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793526900000
-- g = 300000
-- p0 = "error"
-- rows = 200001
-- to = 1793534400000

