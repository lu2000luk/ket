SELECT flag_key AS g0, variant AS g1, count(DISTINCT user_id) AS v
FROM ket.flag_exposures
WHERE env_id = {env:UUID}
  AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC')) AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
GROUP BY g0, g1
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

