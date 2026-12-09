SELECT toString(properties.`plan`) AS g0, sum(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL)) AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND received_at >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND received_at < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ts >= fromUnixTimestamp64Milli({late:Int64}, 'UTC')
  AND event = {f0:String}
GROUP BY g0
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "purchase"
-- from = 1796000000000
-- late = 1795740800000
-- to = 1796000060000

