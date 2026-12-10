SELECT name, toString(series_hash), toUnixTimestamp64Milli(ts) FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND integration_id = {int:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND name IN {names:Array(String)}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- int = "00000000-0000-0000-0000-000000000002"
-- names = ["checkout.orders"]
-- to = 1793491200000

