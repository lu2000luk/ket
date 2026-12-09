SELECT name, toString(series_hash) AS sh, service_name, mapKeys(attrs), mapValues(attrs),
       toUnixTimestamp64Milli(ts) AS t, kind, temporality, monotonic, value, count, sum, bucket_bounds,
       bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset, exp_negative_counts, quantiles,
       quantile_values
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND name IN {names:Array(String)} AND regexp_matches(CASE WHEN coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {m0:String})], '') != '' THEN coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {m0:String})], '') ELSE coalesce(mapValues(attrs)[indexOf(mapKeys(attrs), {m1:String})], '') END, {m2:String}) AND service_name = {m3:String}
ORDER BY name, sh, t DESC LIMIT 1 BY name, sh LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- m0 = "http.route"
-- m1 = "http_route"
-- m2 = "^(?s:/c.*)$"
-- m3 = "checkout"
-- names = ["http.server.requests"]
-- rows = 10001
-- to = 1793498400000

