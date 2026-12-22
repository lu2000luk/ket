SELECT count(*) FROM ket.otel_logs WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793528100000

