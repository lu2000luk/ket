SELECT cast(env_id AS STRING) AS g0, event AS g1, percentile_approx(ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL), 0.95) AS v
FROM ket.events
WHERE env_id IN ({e0:UUID}, {e1:UUID})
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND event = {f0:String}
  AND cast(properties['plan'] AS STRING) = {f1:String}
GROUP BY g0, g1
HAVING count(*) > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- e1 = "01890a5d-ac96-774b-bcce-b302099a8058"
-- f0 = "purchase"
-- f1 = "pro"
-- from = 1796637300000
-- to = 1796637600000

