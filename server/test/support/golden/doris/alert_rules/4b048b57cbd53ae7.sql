SELECT cast(env_id AS STRING) AS g0, coalesce(sum(CASE WHEN status = 'circuit_open' THEN 1 ELSE 0 END), 0) AS v
FROM ket.script_invocations
WHERE env_id IN ({e0:UUID}, {e1:UUID})
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND hook LIKE {f0:String}
GROUP BY g0
HAVING count(*) > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- e1 = "01890a5d-ac96-774b-bcce-b302099a8058"
-- f0 = "crash.%"
-- from = 1796637300000
-- to = 1796637600000

