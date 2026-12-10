SELECT type AS g0, route AS g1, concat(cast(((status) DIV (100)) AS STRING), 'xx') AS g2, count(*) AS v
FROM ket.request_traces
WHERE env_id = {env:UUID}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
GROUP BY g0, g1, g2
HAVING count(*) > 0
ORDER BY v DESC
LIMIT 50001

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

