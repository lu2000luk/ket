SELECT toString(time_ns), service_name, trace_id, span_id, body FROM ket.otel_logs
WHERE env_id = {env:UUID} AND integration_id = {int:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- int = "00000000-0000-0000-0000-000000000002"
-- to = 1793491200000

