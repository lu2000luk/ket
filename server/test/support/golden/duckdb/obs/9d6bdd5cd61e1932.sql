SELECT name, toString(series_hash) AS sh, service_name, mapKeys(attrs), mapValues(attrs),
       toUnixTimestamp64Milli(ts) AS t, kind, temporality, monotonic, value, count, sum, bucket_bounds,
       bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset, exp_negative_counts, quantiles,
       quantile_values
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND name IN {names:Array(String)}
ORDER BY name, sh, t LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- names = ["http.server.requests"]
-- rows = 1000001
-- to = 1793498400000


-- next statement
SELECT name, toString(series_hash) AS sh, service_name, mapKeys(attrs), mapValues(attrs),
       toUnixTimestamp64Milli(ts) AS t, kind, temporality, monotonic, value, count, sum, bucket_bounds,
       bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset, exp_negative_counts, quantiles,
       quantile_values
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts > fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND name IN {names:Array(String)}
ORDER BY name, sh, t LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793491200000
-- names = ["process.cpu.utilization"]
-- rows = 1000001
-- to = 1793498400000

