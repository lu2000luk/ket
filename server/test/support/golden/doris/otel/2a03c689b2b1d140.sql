SELECT any_value(kind), any_value(temporality), count(*) FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND name = {name:String}
  AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- name = "http.server.requests"
-- to = 1793534400000

