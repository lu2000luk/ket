SELECT span_id, toUnixTimestamp64Milli(ts), trace_id, span_id, parent_span_id, name, multiIf(kind = 1, 'internal', kind = 2, 'server', kind = 3, 'client', kind = 4, 'producer', kind = 5, 'consumer', 'unspecified'), multiIf(status_code = 1, 'ok', status_code = 2, 'error', 'unset'), status_message, service_name, duration_ns, (duration_ns / 1000000), scope_name, attrs, resource_attrs, toUnixTimestamp64Milli(ts), span_id
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND if(JSONType(attrs, 'http.request.method') = 'String', JSONExtractString(attrs, 'http.request.method'), JSONExtractRaw(attrs, 'http.request.method')) = {q0:String}
ORDER BY toUnixTimestamp64Milli(ts) DESC, span_id DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "POST"
-- q1 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND if(JSONType(attrs, 'http.request.method') = 'String', JSONExtractString(attrs, 'http.request.method'), JSONExtractRaw(attrs, 'http.request.method')) = {q0:String} LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "POST"
-- q1 = 1790899200000

