SELECT toString(time_ns), toUnixTimestamp64Milli(ts), body, CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END, severity_number, severity_text, service_name, trace_id, span_id, event_name, scope_name, attrs, resource_attrs, toUnixTimestamp64Milli(ts), toString(time_ns)
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q2:Int64}, 'UTC') AND ((positionCaseInsensitiveUTF8(body, {q0:String}) > 0) OR (positionCaseInsensitiveUTF8(body, {q1:String}) > 0))
ORDER BY toUnixTimestamp64Milli(ts) DESC, toString(time_ns) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "timeout"
-- q1 = "card declined"
-- q2 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q2:Int64}, 'UTC') AND ((positionCaseInsensitiveUTF8(body, {q0:String}) > 0) OR (positionCaseInsensitiveUTF8(body, {q1:String}) > 0)) LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "timeout"
-- q1 = "card declined"
-- q2 = 1790899200000

