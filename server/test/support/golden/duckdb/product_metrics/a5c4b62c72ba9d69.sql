SELECT toString(runtime) AS g0, toString(hook_class) AS g1, countIf(wall_us / 1000.0 IS NOT NULL) AS v, sum(wall_us / 1000.0) AS s, countIf(wall_us / 1000.0 <= {b0:Float64}) AS b0, countIf(wall_us / 1000.0 <= {b1:Float64}) AS b1, countIf(wall_us / 1000.0 <= {b2:Float64}) AS b2, countIf(wall_us / 1000.0 <= {b3:Float64}) AS b3, countIf(wall_us / 1000.0 <= {b4:Float64}) AS b4, countIf(wall_us / 1000.0 <= {b5:Float64}) AS b5, countIf(wall_us / 1000.0 <= {b6:Float64}) AS b6, countIf(wall_us / 1000.0 <= {b7:Float64}) AS b7, countIf(wall_us / 1000.0 <= {b8:Float64}) AS b8, countIf(wall_us / 1000.0 <= {b9:Float64}) AS b9, countIf(wall_us / 1000.0 <= {b10:Float64}) AS b10
FROM ket.script_invocations
WHERE env_id = {env:UUID}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY g0, g1
HAVING count() > 0
ORDER BY v DESC
LIMIT 50001

-- b0 = 5.0
-- b1 = 10.0
-- b10 = 10000.0
-- b2 = 25.0
-- b3 = 50.0
-- b4 = 100.0
-- b5 = 250.0
-- b6 = 500.0
-- b7 = 1000.0
-- b8 = 2500.0
-- b9 = 5000.0
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796000000000
-- to = 1796000060000

