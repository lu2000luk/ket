SELECT count() FROM (SELECT 1 AS one FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND name = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "queue.depth"
-- q1 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND name = {q0:String}
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "queue.depth"
-- q1 = 1790899200000


-- next statement
SELECT intDiv(toUnixTimestamp64Milli(ts), {q2:Int64}) * {q2:Int64} AS k0, count() AS n, avg(value)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND name = {q0:String}
GROUP BY k0
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "queue.depth"
-- q1 = 1790899200000
-- q2 = 60000

