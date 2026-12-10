SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64} - 1) DIV ({g:Int64})) + 1 AS b, service_name AS g0, severity_number AS g1, severity_text AS g2, trace_id AS g3, event_name AS g4, source AS g5, resource_attrs AS g6, attrs AS g7, count(*) AS n, sum(char_length(body)) AS nb
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND service_name = {p0:String} AND (locate({p1:String}, body) > 0)
GROUP BY b, g0, g1, g2, g3, g4, g5, g6, g7
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793526900000
-- g = 300000
-- p0 = "checkout"
-- p1 = "error"
-- rows = 200001
-- to = 1793534400000

