SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(time_ns AS STRING), severity_number, severity_text, body, event_name,
       service_name, trace_id, span_id, scope_name, attrs, resource_attrs, cast(user_id AS STRING), distinct_id
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND (from_millisecond({c_ts:Int64}) > ts OR (from_millisecond({c_ts:Int64}) = ts AND {c_ns:UInt64} > time_ns)) AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND severity_number >= {sev:UInt8} AND service_name = {service:String} AND locate(lower({q:String}), lower(body)) > 0 AND trace_id = {trace:String} AND span_id = {span:String} AND user_id = {user:UUID} AND json_extract_string(attrs, concat('$.', {ak0:String})) = {av0:String}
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

