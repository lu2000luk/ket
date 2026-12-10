SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(request_id AS STRING), trace_id, type, route, method, status, error_code, (duration_us / 1000), (ttfb_us / 1000), bytes_in, bytes_out, source, model, alias, provider, keep_reason, node, country, ip, user_agent, distinct_id, cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(request_id AS STRING)
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND (status = {q0:Float64} AND method = {q1:String})
ORDER BY cast(unix_timestamp(ts) * 1000 AS BIGINT) DESC, cast(request_id AS STRING) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 500.0
-- q1 = "POST"
-- q2 = 1790899200000


-- next statement
SELECT count(*) FROM (SELECT 1 AS one FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND (status = {q0:Float64} AND method = {q1:String}) LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 500.0
-- q1 = "POST"
-- q2 = 1790899200000

