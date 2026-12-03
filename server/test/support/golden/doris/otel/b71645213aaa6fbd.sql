SELECT span_id, parent_span_id, name, kind, status_code, status_message, service_name, scope_name,
       cast(start_ns AS STRING), cast(duration_ns AS STRING), attrs, resource_attrs, events, links, cast(user_id AS STRING),
       distinct_id, cast(session_id AS STRING)
FROM ket.otel_spans
WHERE env_id = {env:UUID} AND trace_id = {trace:String} AND ts >= from_millisecond({from:Int64})
ORDER BY start_ns, span_id LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 5001
-- trace = "5b8efff798038103d269b633813fc60c"

