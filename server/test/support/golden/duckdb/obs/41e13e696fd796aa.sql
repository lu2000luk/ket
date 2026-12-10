SELECT toString(time_ns), toUnixTimestamp64Milli(ts), body, CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END, severity_number, severity_text, service_name, trace_id, span_id, event_name, scope_name, attrs, resource_attrs, toUnixTimestamp64Milli(ts), toString(time_ns)
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q7:Int64}, 'UTC') AND ((positionCaseInsensitiveUTF8(body, {q0:String}) > 0) AND (ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({q2:Int64}, 'UTC')) AND service_name = {q3:String} AND NOT (CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q4:String}) AND (CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q5:String} OR CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q6:String}))
ORDER BY toUnixTimestamp64Milli(ts) DESC, toString(time_ns) DESC LIMIT 10 OFFSET 0

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "order"
-- q1 = 1793527200000
-- q2 = 1793534400000
-- q3 = "checkout"
-- q4 = "debug"
-- q5 = "error"
-- q6 = "warn"
-- q7 = 1790899200000


-- next statement
SELECT count() FROM (SELECT 1 AS one FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({q7:Int64}, 'UTC') AND ((positionCaseInsensitiveUTF8(body, {q0:String}) > 0) AND (ts >= fromUnixTimestamp64Milli({q1:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({q2:Int64}, 'UTC')) AND service_name = {q3:String} AND NOT (CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q4:String}) AND (CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q5:String} OR CASE WHEN severity_number BETWEEN 1 AND 4 THEN 'trace' WHEN severity_number BETWEEN 5 AND 8 THEN 'debug' WHEN severity_number BETWEEN 9 AND 12 THEN 'info' WHEN severity_number BETWEEN 13 AND 16 THEN 'warn' WHEN severity_number BETWEEN 17 AND 20 THEN 'error' WHEN severity_number BETWEEN 21 AND 24 THEN 'fatal' WHEN severity_text = '' THEN 'unspecified' ELSE lower(severity_text) END = {q6:String})) LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = "order"
-- q1 = 1793527200000
-- q2 = 1793534400000
-- q3 = "checkout"
-- q4 = "debug"
-- q5 = "error"
-- q6 = "warn"
-- q7 = 1790899200000

