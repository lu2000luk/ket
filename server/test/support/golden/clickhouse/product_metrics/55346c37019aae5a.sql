SELECT event AS g0, os AS g1, count() AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND received_at >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND received_at < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ts >= fromUnixTimestamp64Milli({late:Int64}, 'UTC')
  AND event LIKE {f0:String}
GROUP BY g0, g1
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "sign%"
-- from = 1796000000000
-- late = 1795740800000
-- to = 1796000060000

