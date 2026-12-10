SELECT cast(status AS STRING) AS g0, coalesce(sum(CASE WHEN status IN ('error', 'timeout', 'killed', 'effect_rejected') THEN 1 ELSE 0 END), 0) AS v
FROM ket.script_invocations
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND hook LIKE {f0:String}
GROUP BY g0
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "event.%"
-- from = 1796000000000
-- to = 1796000060000

