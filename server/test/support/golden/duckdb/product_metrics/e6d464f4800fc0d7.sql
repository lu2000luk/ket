SELECT toString(status) AS g0, countIf(status IN ('error', 'timeout', 'killed', 'effect_rejected')) AS v
FROM ket.script_invocations
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND hook LIKE {f0:String}
GROUP BY g0
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "event.%"
-- from = 1796000000000
-- to = 1796000060000

