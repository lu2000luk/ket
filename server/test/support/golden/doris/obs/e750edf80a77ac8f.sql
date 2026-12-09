SELECT span_id, cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, span_id, parent_span_id, name, CASE WHEN kind = 1 THEN 'internal' WHEN kind = 2 THEN 'server' WHEN kind = 3 THEN 'client' WHEN kind = 4 THEN 'producer' WHEN kind = 5 THEN 'consumer' ELSE 'unspecified' END, CASE WHEN status_code = 1 THEN 'ok' WHEN status_code = 2 THEN 'error' ELSE 'unset' END, status_message, service_name, duration_ns, (duration_ns / 1000000), scope_name, attrs, resource_attrs, cast(unix_timestamp(ts) * 1000 AS BIGINT), span_id
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND (CASE WHEN status_code = 1 THEN 'ok' WHEN status_code = 2 THEN 'error' ELSE 'unset' END = {q0:String} AND ((duration_ns / 1000000) >= {q1:Float64}))
ORDER BY cast(unix_timestamp(ts) * 1000 AS BIGINT) DESC, span_id DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "error"
-- q1 = 100.0
-- q2 = 1790899200000


-- next statement
SELECT count(*) FROM (SELECT 1 AS one FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q2:Int64}) AND (CASE WHEN status_code = 1 THEN 'ok' WHEN status_code = 2 THEN 'error' ELSE 'unset' END = {q0:String} AND ((duration_ns / 1000000) >= {q1:Float64})) LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "error"
-- q1 = 100.0
-- q2 = 1790899200000

