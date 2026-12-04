SELECT span_id, parent_span_id, name, kind, status_code, status_message, service_name, scope_name,
       toString(start_ns), toString(duration_ns), attrs, resource_attrs, events, links, toString(user_id),
       distinct_id, toString(session_id)
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND trace_id = {trace:String} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
ORDER BY start_ns, span_id LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 5001
-- trace = "5b8efff798038103d269b633813fc60c"

