SELECT resolved_model AS g0, countIf(status != 'ok') * 100.0 / greatest(count(), 1) AS v
FROM ket.ai_requests
WHERE env_id IN ({e0:UUID})
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND provider = {f0:String}
GROUP BY g0
HAVING count() > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- f0 = "openai"
-- from = 1796637300000
-- to = 1796637600000

