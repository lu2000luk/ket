SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(time_ns AS STRING), severity_number, severity_text, body, event_name,
       service_name, trace_id, span_id, scope_name, attrs, resource_attrs, cast(user_id AS STRING), distinct_id
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
ORDER BY ts DESC, time_ns DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 101
-- to = 1793534400000

