SELECT service_name, toString(start_ns), toString(duration_ns), trace_id, span_id, parent_span_id, trace_state, name,
       kind, status_code, status_message, attrs, events, links, dropped, scope_version,
       resource_attrs, scope_name, flags, source, toString(integration_id)
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 200
-- to = 1793528100000

