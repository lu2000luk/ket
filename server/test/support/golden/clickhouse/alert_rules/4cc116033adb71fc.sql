SELECT toString(env_id) AS g0, event AS g1, quantile(0.95)(ifNotFinite(toFloat64OrNull(toString(properties.`amount`)), NULL)) AS v
FROM ket.events
WHERE env_id IN ({e0:UUID}, {e1:UUID})
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND event = {f0:String}
  AND toString(properties.`plan`) = {f1:String}
GROUP BY g0, g1
HAVING count() > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- e1 = "01890a5d-ac96-774b-bcce-b302099a8058"
-- f0 = "purchase"
-- f1 = "pro"
-- from = 1796637300000
-- to = 1796637600000

