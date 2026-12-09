SELECT resolved_model AS g0, concat(toString(intDiv(http_status, 100)), 'xx') AS g1, count() AS v
FROM ket.ai_requests
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY g0, g1
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

