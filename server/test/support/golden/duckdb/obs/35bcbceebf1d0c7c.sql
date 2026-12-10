SELECT count() FROM (SELECT 1 AS one FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- q1 = "error"


-- next statement
SELECT count() AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true AND CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q1:String}
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- q1 = "error"

