SELECT cast(properties['plan'] AS STRING) AS g0, sum(ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL)) AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND received_at >= from_millisecond({from:Int64}) AND received_at < from_millisecond({to:Int64}) AND ts >= from_millisecond({late:Int64})
  AND event = {f0:String}
GROUP BY g0
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "purchase"
-- from = 1796000000000
-- late = 1795740800000
-- to = 1796000060000

