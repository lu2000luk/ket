SELECT DISTINCT k FROM (
  SELECT arrayJoin(JSONExtractKeys(resource_attrs)) AS k FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
    AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND resource_attrs != '' AND resource_attrs != '{}'
) AS x
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000


-- next statement
SELECT DISTINCT k FROM (
  SELECT arrayJoin(JSONExtractKeys(attrs)) AS k FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
    AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND attrs != '' AND attrs != '{}'
) AS x
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

