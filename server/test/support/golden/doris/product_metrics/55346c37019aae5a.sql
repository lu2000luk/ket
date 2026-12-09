SELECT event AS g0, os AS g1, count(*) AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND event LIKE {f0:String}
GROUP BY g0, g1
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "sign%"
-- from = 1796000000000
-- to = 1796000060000

