SELECT intDiv(toUnixTimestamp64Milli(ts) - {from:Int64} - 1, {g:Int64}) + 1 AS b, toString(status) AS g0, count() AS n, 0 AS nb
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY b, g0
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793526900000
-- g = 300000
-- rows = 200001
-- to = 1793534400000

