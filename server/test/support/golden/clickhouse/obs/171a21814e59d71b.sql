SELECT DISTINCT k FROM (
  SELECT arrayJoin(JSONExtractKeys(resource_attrs)) AS k FROM ket.otel_spans
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
    AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND length(resource_attrs) > 2
) AS x
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

