SELECT concat(cast(series_hash AS STRING), '-', cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS STRING)), cast(unix_timestamp(ts) * 1000 AS BIGINT), name, kind, unit, service_name, value, count, sum, min, max, map_keys(attrs), map_values(attrs), resource_attrs, cast(unix_timestamp(ts) * 1000 AS BIGINT), concat(cast(series_hash AS STRING), '-', cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS STRING))
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND coalesce(map_values(attrs)[array_position(map_keys(attrs), {q0:String})], '') = {q1:String}
ORDER BY cast(unix_timestamp(ts) * 1000 AS BIGINT) DESC, concat(cast(series_hash AS STRING), '-', cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS STRING)) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "http.route"
-- q1 = "/cart"
-- q2 = 1790899200000


-- next statement
SELECT count(*) FROM (SELECT 1 AS one FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND coalesce(map_values(attrs)[array_position(map_keys(attrs), {q0:String})], '') = {q1:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "http.route"
-- q1 = "/cart"
-- q2 = 1790899200000

