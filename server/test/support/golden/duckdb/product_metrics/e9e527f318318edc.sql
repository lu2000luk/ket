SELECT country_code AS g0, count(DISTINCT user_id) AS v
FROM ket.events
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND toString(properties.`plan`) = {f0:String}
GROUP BY g0
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "pro"
-- from = 1796000000000
-- to = 1796000060000

