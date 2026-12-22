SELECT count() FROM ket.otel_logs WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793528100000

