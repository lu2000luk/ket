SELECT service_name, cast(time_ns AS STRING), cast(unix_timestamp(observed_ts) * 1000 AS BIGINT), severity_number, severity_text, body,
       event_name, trace_id, span_id, attrs, dropped,
       resource_attrs, scope_name, flags, source, cast(integration_id AS STRING)
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 200
-- to = 1793528100000

