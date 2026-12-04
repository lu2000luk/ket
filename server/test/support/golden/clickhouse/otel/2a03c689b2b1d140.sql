SELECT any(kind), any(temporality), count() FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND name = {name:String}
  AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- name = "http.server.requests"
-- to = 1793534400000

