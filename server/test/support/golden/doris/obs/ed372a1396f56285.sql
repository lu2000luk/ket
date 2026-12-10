SELECT ((cast(unix_timestamp(ts) * 1000 AS BIGINT) - {from:Int64} - 1) DIV ({g:Int64})) + 1 AS b, cast(status AS STRING) AS g0, count(*) AS n, 0 AS nb
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64})
GROUP BY b, g0
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793526900000
-- g = 300000
-- rows = 200001
-- to = 1793534400000

