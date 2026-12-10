SELECT v FROM (
  SELECT DISTINCT sp.name AS v
  FROM ket.otel_spans AS sp
  WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ((sp.service_name = {p0:String} AND sp.kind = {p1:Int64}))
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- p1 = 2
-- to = 1793534400000

