SELECT count() FROM (SELECT 1 AS one FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT if(JSONType(toJSONString(properties), 'plan') = 'String', JSONExtractString(toJSONString(properties), 'plan'), JSONExtractRaw(toJSONString(properties), 'plan')) AS k0, count() AS n
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
GROUP BY k0
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000

