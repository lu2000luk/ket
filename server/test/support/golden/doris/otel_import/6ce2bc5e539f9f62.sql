SELECT name, cast(series_hash AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT) FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND integration_id = {int:UUID} AND ts >= from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND name IN {names:Array(String)}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- int = "00000000-0000-0000-0000-000000000002"
-- names = ["checkout.orders"]
-- to = 1793491200000

