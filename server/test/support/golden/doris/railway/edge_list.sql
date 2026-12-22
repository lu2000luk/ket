-- list
SELECT cast(unix_timestamp(ts) * 1000 AS BIGINT), edge_request_id, cast(request_id AS STRING), service_id, deployment_id, replica_id, method,
path, host, status, total_ms, upstream_ms, edge_region, upstream_address, upstream_proto, downstream_proto,
upstream_errors, response_details, ip, user_agent, rx_bytes, tx_bytes, edge_only, edge_kind, cache_status,
security_action, worker_script FROM edge_http_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND status = {status:UInt16} AND edge_kind = {edge_kind:String} AND edge_region = {edge_region:String} AND replica_id = {replica_id:String} AND deployment_id = {deployment_id:String} AND service_id = {service_id:String} AND status >= {s_lo:UInt16} AND status < {s_hi:UInt16} AND edge_only = 1 AND (ts < from_millisecond({c_ts:Int64}) OR (ts = from_millisecond({c_ts:Int64}) AND edge_request_id < {c_id:String})) AND edge_only = 0
ORDER BY ts DESC, edge_request_id DESC LIMIT {limit:UInt32};
