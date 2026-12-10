SELECT trace_id, span_id FROM ket.otel_spans
WHERE env_id = {env:UUID} AND integration_id = {int:UUID} AND ts >= from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND trace_id IN {ids:Array(String)}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- ids = ["5b8efff798038103d269b633813fc60c"]
-- int = "00000000-0000-0000-0000-000000000002"
-- to = 1793491200000

