SELECT distinct_id, event, ts FROM ket.events
WHERE env_id = {env:UUID} AND source = 'sdk' AND distinct_id IN {ids:Array(String)}
  AND event IN {names:Array(String)} AND ts >= {from:DateTime64(3)} AND ts <= {to:DateTime64(3)}
LIMIT 100000

-- env = "00000000-0000-0000-0000-0000000000e1"
-- from = ~U[2026-12-01 09:59:58.000Z]
-- ids = ["u1", "u2"]
-- names = ["$pageview"]
-- to = ~U[2026-12-01 10:00:02.000Z]

