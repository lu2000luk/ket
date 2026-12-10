SELECT concat(toString(series_hash), '-', toString(toUnixTimestamp64Milli(ts))), toUnixTimestamp64Milli(ts), name, kind, unit, service_name, value, count, sum, min, max, mapKeys(attrs), mapValues(attrs), resource_attrs, toUnixTimestamp64Milli(ts), concat(toString(series_hash), '-', toString(toUnixTimestamp64Milli(ts)))
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND name = {q0:String}
ORDER BY toUnixTimestamp64Milli(ts) DESC, concat(toString(series_hash), '-', toString(toUnixTimestamp64Milli(ts))) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "http.server.duration"
-- q1 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND name = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "http.server.duration"
-- q1 = 1790899200000

