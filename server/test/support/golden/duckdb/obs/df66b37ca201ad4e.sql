SELECT count() FROM (SELECT 1 AS one FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count() AS n
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT service_name AS k0, count() AS n
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
GROUP BY k0
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT service_name AS k0, span_id, toUnixTimestamp64Milli(ts), trace_id, span_id, parent_span_id, name, CASE WHEN kind = 1 THEN 'internal' WHEN kind = 2 THEN 'server' WHEN kind = 3 THEN 'client' WHEN kind = 4 THEN 'producer' WHEN kind = 5 THEN 'consumer' ELSE 'unspecified' END, CASE WHEN status_code = 1 THEN 'ok' WHEN status_code = 2 THEN 'error' ELSE 'unset' END, status_message, service_name, duration_ns, (duration_ns / 1000000), scope_name, attrs, resource_attrs
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q0:Int64}, 'UTC') AND true
ORDER BY k0, (duration_ns / 1000000) DESC LIMIT 1 BY k0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000

