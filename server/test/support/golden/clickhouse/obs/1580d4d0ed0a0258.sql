SELECT count() FROM (SELECT 1 AS one FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q2:Int64}, 'UTC') AND (ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({q1:Int64}, 'UTC')) LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1793527200000
-- q1 = 1793534400000
-- q2 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q2:Int64}, 'UTC') AND (ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({q1:Int64}, 'UTC'))
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1793527200000
-- q1 = 1793534400000
-- q2 = 1790899200000


-- next statement
SELECT intDiv(toUnixTimestamp64Milli(ts), {q3:Int64}) * {q3:Int64} AS k0, count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q2:Int64}, 'UTC') AND (ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({q1:Int64}, 'UTC'))
GROUP BY k0
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1793527200000
-- q1 = 1793534400000
-- q2 = 1790899200000
-- q3 = 300000

