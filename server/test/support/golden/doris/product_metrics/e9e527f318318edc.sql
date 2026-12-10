SELECT country_code AS g0, approx_count_distinct(user_id) AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND cast(properties['plan'] AS STRING) = {f0:String}
GROUP BY g0
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "pro"
-- from = 1796000000000
-- to = 1796000060000

