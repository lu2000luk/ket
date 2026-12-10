SELECT count(*) FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000

