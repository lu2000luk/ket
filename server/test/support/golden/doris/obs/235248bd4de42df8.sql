SELECT name, cast(series_hash AS STRING) AS sh, service_name, map_keys(attrs), map_values(attrs),
       cast(unix_timestamp(ts) * 1000 AS BIGINT) AS t, kind, temporality, monotonic, value, count, sum, bucket_bounds,
       bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset, exp_negative_counts, quantiles,
       quantile_values
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > from_millisecond({from:Int64}) AND ts <= from_millisecond({to:Int64}) AND name IN {names:Array(String)} AND if(coalesce(map_values(attrs)[array_position(map_keys(attrs), {m0:String})], '') != '', coalesce(map_values(attrs)[array_position(map_keys(attrs), {m0:String})], ''), coalesce(map_values(attrs)[array_position(map_keys(attrs), {m1:String})], '')) != {m2:String} AND regexp(service_name, {m3:String})
ORDER BY name, sh, t LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- m0 = "http.route"
-- m1 = "http_route"
-- m2 = "/cart"
-- m3 = "^(?s:check.*)$"
-- names = ["http.server.requests"]
-- rows = 1000001
-- to = 1793498400000

