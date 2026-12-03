SELECT toString(env_id) AS g0, resolved_model AS g1, countIf(status != 'ok') * 100.0 / greatest(count(), 1) AS v
FROM ket.ai_requests
WHERE env_id IN ({e0:UUID}, {e1:UUID})
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND provider = {f0:String}
GROUP BY g0, g1
HAVING count() > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- e1 = "01890a5d-ac96-774b-bcce-b302099a8058"
-- f0 = "openai"
-- from = 1796637300000
-- to = 1796637600000

