SELECT count() FROM (SELECT 1 AS one FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true AND ((duration_us / 1000) < {q1:Float64})
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- q1 = 100.0
-- q2 = 100.0
-- q3 = 1000.0
-- q4 = 1000.0


-- next statement
SELECT count() AS n
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true AND ((duration_us / 1000) >= {q2:Float64} AND (duration_us / 1000) < {q3:Float64})
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- q1 = 100.0
-- q2 = 100.0
-- q3 = 1000.0
-- q4 = 1000.0


-- next statement
SELECT count() AS n
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true AND ((duration_us / 1000) >= {q4:Float64})
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- q1 = 100.0
-- q2 = 100.0
-- q3 = 1000.0
-- q4 = 1000.0

