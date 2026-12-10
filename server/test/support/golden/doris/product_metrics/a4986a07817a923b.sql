SELECT coalesce(sum(CASE WHEN cast(cache AS STRING) != 'none' THEN 1 ELSE 0 END), 0) AS v
FROM ket.ai_requests
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

