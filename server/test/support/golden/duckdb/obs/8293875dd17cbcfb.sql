SELECT span_id, toUnixTimestamp64Milli(ts), trace_id, span_id, parent_span_id, name, CASE WHEN kind = 1 THEN 'internal' WHEN kind = 2 THEN 'server' WHEN kind = 3 THEN 'client' WHEN kind = 4 THEN 'producer' WHEN kind = 5 THEN 'consumer' ELSE 'unspecified' END, CASE WHEN status_code = 1 THEN 'ok' WHEN status_code = 2 THEN 'error' ELSE 'unset' END, status_message, service_name, duration_ns, (duration_ns / 1000000), scope_name, attrs, resource_attrs, toUnixTimestamp64Milli(ts), span_id
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND json_extract_string(attrs, '$."http.request.method"') = {q0:String}
ORDER BY toUnixTimestamp64Milli(ts) DESC, span_id DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "POST"
-- q1 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND json_extract_string(attrs, '$."http.request.method"') = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "POST"
-- q1 = 1790899200000

