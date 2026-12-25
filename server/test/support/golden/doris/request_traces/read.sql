-- list
SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, root_span_id, client_request_id, type, route, method,
op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
asn, user_agent, cast(user_id AS STRING), distinct_id, cast(key_id AS STRING), cast(member_id AS STRING), cast(ai_request_id AS STRING),
model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled FROM request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND type = {type:String} AND route = {route:String} AND method = {method:String} AND op = {op:String} AND status = {status:UInt16} AND error_code = {error_code:String} AND model = {model:String} AND provider = {provider:String} AND keep_reason = {keep_reason:String} AND user_id = {user_id:UUID} AND key_id = {key_id:UUID} AND array_contains(script_ids, {script_id:UUID}) AND edge_kind = {edge_kind:String} AND edge_request_id = {edge_request_id:String} AND edge_region = {edge_region:String} AND replica_id = {replica_id:String} AND replica_region = {replica_region:String} AND deployment_id = {deployment_id:String} AND status >= {s_lo:UInt16} AND status < {s_hi:UInt16} AND duration_us >= {min_us:UInt64} AND edge_kind != '' AND edge_queue_us >= {min_edge_us:UInt32} AND (status >= 500 OR error_count > 0 OR error_code != '') AND array_exists(l -> starts_with(l, {link_kind:String}), links) AND status < 500 AND error_count = 0 AND error_code = '' AND source = {source:String} AND (source = 'other' OR source = '') AND starts_with(edge_request_id, {edge_request_id:String}) AND (ts < from_millisecond({c_ts:Int64}) OR (ts = from_millisecond({c_ts:Int64}) AND request_id < {c_id:UUID}))
ORDER BY ts DESC, request_id DESC LIMIT {limit:UInt32};

-- get_request
SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, root_span_id, client_request_id, type, route, method,
op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
asn, user_agent, cast(user_id AS STRING), distinct_id, cast(key_id AS STRING), cast(member_id AS STRING), cast(ai_request_id AS STRING),
model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled FROM request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
  AND ts < from_millisecond({to:Int64}) AND request_id = {rid:UUID}
ORDER BY ts DESC LIMIT 1;

-- get_trace
SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, root_span_id, client_request_id, type, route, method,
op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
asn, user_agent, cast(user_id AS STRING), distinct_id, cast(key_id AS STRING), cast(member_id AS STRING), cast(ai_request_id AS STRING),
model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled FROM request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
  AND ts < from_millisecond({to:Int64}) AND trace_id = {tid:String}
ORDER BY ts DESC LIMIT 1;

-- get_client
SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, root_span_id, client_request_id, type, route, method,
op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
asn, user_agent, cast(user_id AS STRING), distinct_id, cast(key_id AS STRING), cast(member_id AS STRING), cast(ai_request_id AS STRING),
model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled FROM request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
  AND ts < from_millisecond({to:Int64}) AND (client_request_id = {cid:String} OR edge_request_id = {eid:String})
ORDER BY ts DESC LIMIT 1;

-- get_ray
SELECT cast(request_id AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), trace_id, root_span_id, client_request_id, type, route, method,
op, listener, status, error_code, duration_us, ttfb_us, post_us, bytes_in, bytes_out, ip, country, region, city,
asn, user_agent, cast(user_id AS STRING), distinct_id, cast(key_id AS STRING), cast(member_id AS STRING), cast(ai_request_id AS STRING),
model, alias, provider, ai_cache, script_ids, invocation_ids, cache_hits, links, span_count, error_count,
keep_reason, partial, node, ket_version, retention_days, source, edge_kind, edge_request_id, edge_region,
edge_queue_us, replica_id, replica_region, deployment_id, client_traced, client_sampled FROM request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
  AND ts < from_millisecond({to:Int64}) AND (client_request_id = {cid:String} OR starts_with(edge_request_id, {eid:String}))
ORDER BY ts DESC LIMIT 1;

-- spans
SELECT span_id, parent_span_id, name, kind, status_code, status_message, start_ns, duration_ns, attrs, events, links, source, service_name
FROM otel_spans
WHERE env_id = {env:UUID} AND (service_name = 'ket' OR scope_name = 'railway' OR source IN ('cloudflare', 'cloudflare:tail'))
  AND trace_id = {tid:String}
  AND ts >= from_millisecond({s_from:Int64}) AND ts <= from_millisecond({s_to:Int64})
ORDER BY CASE WHEN source IN ('cloudflare', 'cloudflare:tail') THEN 1 ELSE 0 END, start_ns LIMIT {max:UInt32};

-- worker_spans
SELECT span_id, parent_span_id, name, kind, status_code, status_message, start_ns, duration_ns, attrs, events, links, source, service_name
FROM otel_spans
WHERE env_id = {env:UUID} AND source IN ('cloudflare', 'cloudflare:tail')
  AND ts >= from_millisecond({w_from:Int64}) AND ts <= from_millisecond({w_to:Int64})
  AND json_extract_string(attrs, '$."cloudflare.ray_id"') IN {rays:Array(String)}
ORDER BY start_ns LIMIT {max:UInt32};

-- parent_ray
SELECT response_details FROM edge_http_logs
WHERE env_id = {env:UUID} AND edge_kind = 'cloudflare' AND edge_request_id IN {rays:Array(String)}
ORDER BY ts DESC LIMIT 1;

-- cloudflare_events
SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), event_name, attrs FROM otel_logs
WHERE env_id = {env:UUID} AND source = 'cloudflare:logpush'
  AND event_name IN ('cloudflare.firewall_events', 'cloudflare.invocation')
  AND ts >= from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64})
  AND json_extract_string(attrs, '$."cloudflare.ray_id"') IN {rays:Array(String)}
ORDER BY ts DESC LIMIT {max:UInt32};

-- invocations
SELECT cast(inv_id AS STRING), cast(script_id AS STRING), hook, hook_class, status, cast(unix_timestamp(ts) * 1000 AS BIGINT), wall_us
FROM script_invocations
WHERE env_id = {env:UUID} AND request_id IN ({rid:String}, {aid:String})
  AND ts >= from_millisecond({i_from:Int64}) AND ts < from_millisecond({i_to:Int64})
ORDER BY ts LIMIT 100;
