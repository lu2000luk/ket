SELECT event AS g0, sum(count) AS v
FROM ket.ingest_warnings
WHERE env_id IN ({e0:UUID})
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
  AND code = {f0:String}
GROUP BY g0
HAVING count() > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- f0 = "property_too_long"
-- from = 1796637300000
-- to = 1796637600000

