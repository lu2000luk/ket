SELECT coalesce(sum(CASE WHEN ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL) IS NOT NULL THEN 1 ELSE 0 END), 0) AS v, sum(ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL)) AS s, coalesce(sum(CASE WHEN ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL) <= {b0:Float64} THEN 1 ELSE 0 END), 0) AS b0, coalesce(sum(CASE WHEN ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL) <= {b1:Float64} THEN 1 ELSE 0 END), 0) AS b1, coalesce(sum(CASE WHEN ifnull(cast(cast(properties['amount'] AS STRING) AS DOUBLE), NULL) <= {b2:Float64} THEN 1 ELSE 0 END), 0) AS b2
FROM ket.events
WHERE env_id = {env:UUID}
  AND received_at >= from_millisecond({from:Int64}) AND received_at < from_millisecond({to:Int64}) AND ts >= from_millisecond({late:Int64})
  AND event = {f0:String}
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- b0 = 1.0
-- b1 = 10.0
-- b2 = 100.0
-- env = "00000000-0000-0000-0000-000000000001"
-- f0 = "purchase"
-- from = 1796000000000
-- late = 1795740800000
-- to = 1796000060000

