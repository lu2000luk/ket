SELECT approx_count_distinct(user_id) AS v
FROM ket.events
WHERE env_id IN ({e0:UUID})
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
  AND event LIKE {f0:String}
HAVING count(*) > 0
LIMIT 1000

-- e0 = "01890a5d-ac96-774b-bcce-b302099a8057"
-- f0 = "sign%"
-- from = 1796637300000
-- to = 1796637600000

