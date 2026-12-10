SELECT countIf(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) IS NOT NULL) AS v, sum(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL)) AS s, countIf(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) <= {b0:Float64}) AS b0, countIf(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) <= {b1:Float64}) AS b1, countIf(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL) <= {b2:Float64}) AS b2
FROM ket.events
WHERE env_id = {env:UUID}
  AND received_at >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND received_at < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ts >= fromUnixTimestamp64Milli({late:Int64}, 'UTC')
  AND event = {f0:String}
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- b0 = 1.0
-- b1 = 10.0
-- b2 = 100.0
-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "purchase"
-- from = 1796000000000
-- late = 1795740800000
-- to = 1796000060000

