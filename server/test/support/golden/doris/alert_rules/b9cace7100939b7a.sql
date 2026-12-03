SELECT cast(env_id AS STRING) AS g0, cast(script_id AS STRING) AS g1, coalesce(sum(CASE WHEN status IN ('error', 'timeout', 'killed', 'effect_rejected') THEN 1 ELSE 0 END), 0) * 100.0 / greatest(count(*), 1) AS v
FROM ket.script_invocations
WHERE env_id IN ({e0:UUID}, {e1:UUID})
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0, g1
HAVING count(*) > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- e1 = "01890a5d-ac96-774b-bcce-b302099a8058"
-- from = 1796637300000
-- to = 1796637600000

