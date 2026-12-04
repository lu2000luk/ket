SELECT b, g, sum(d) AS v FROM (
  SELECT intDiv(toUnixTimestamp(ts), {step:UInt32}) * {step:UInt32} AS b, coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {gk:String})], '') AS g, series_hash, max(value) - min(value) AS d
  FROM ket.otel_metrics WHERE env_id = {env:UUID} AND name = {name:String} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {fv0:String} AND coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {fk1:String})], '') = {fv1:String}
  GROUP BY b, g, series_hash
) AS t
GROUP BY b, g ORDER BY g, b

-- env = "00000000-0000-0000-0000-000000000001"
-- fk1 = "method"
-- from = 1793527200000
-- fv0 = "checkout"
-- fv1 = "GET"
-- gk = "http.route"
-- name = "http.server.requests"
-- step = 60
-- to = 1793534400000

