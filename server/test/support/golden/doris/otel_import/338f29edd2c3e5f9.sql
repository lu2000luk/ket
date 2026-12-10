SELECT cast(time_ns AS STRING), service_name, trace_id, span_id, body FROM ket.otel_logs
WHERE env_id = {env:UUID} AND integration_id = {int:UUID} AND ts >= from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64})

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- int = "00000000-0000-0000-0000-000000000002"
-- to = 1793491200000

