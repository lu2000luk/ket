SELECT toUnixTimestamp64Milli(ts), toString(time_ns), severity_number, severity_text, body, event_name,
       service_name, trace_id, span_id, scope_name, attrs, resource_attrs, toString(user_id), distinct_id
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') > ts OR (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC') = ts AND {c_ns:UInt64} > time_ns)) AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND severity_number >= {sev:UInt8} AND service_name = {service:String} AND positionCaseInsensitiveUTF8(body, {q:String}) > 0 AND trace_id = {trace:String} AND span_id = {span:String} AND user_id = {user:UUID} AND JSONExtractString(attrs, {ak0:String}) = {av0:String}
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- ak0 = "reason"
-- av0 = "declined"
-- c_ns = 42
-- c_ts = 1793491200000
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- q = "order"
-- service = "checkout"
-- sev = 13
-- span = "eee19b7ec3c1b174"
-- to = 1793534400000
-- trace = "5b8efff798038103d269b633813fc60c"
-- user = "0193f1c2-0000-7000-8000-000000000001"

