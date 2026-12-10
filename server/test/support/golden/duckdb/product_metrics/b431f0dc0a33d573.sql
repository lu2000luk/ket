SELECT question_id AS g0, countIf(rating >= 4) * 100.0 / count() AS v
FROM ket.feedback
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND rating_scale = 5 AND rating >= 1
GROUP BY g0
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

