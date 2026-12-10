SELECT method AS g0, coalesce(sum(CASE WHEN status >= 500 THEN 1 ELSE 0 END), 0) AS v
FROM ket.request_traces
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

