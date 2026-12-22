SELECT service_name, name, toString(series_hash), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(start_ts), kind,
       unit, temporality, monotonic, mapKeys(attrs), mapValues(attrs), value, count, sum, min, max,
       bucket_bounds, bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset,
       exp_negative_counts, quantiles, quantile_values,
       resource_attrs, scope_name, flags, source, toString(integration_id)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 200
-- to = 1793528100000

