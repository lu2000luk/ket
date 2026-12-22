SELECT service_name, name, cast(series_hash AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT), cast(unix_timestamp(start_ts) * 1000 AS BIGINT), kind,
       unit, temporality, monotonic, map_keys(attrs), map_values(attrs), value, count, sum, min, max,
       bucket_bounds, bucket_counts, exp_scale, exp_zero_count, exp_offset, exp_negative_offset,
       exp_negative_counts, quantiles, quantile_values,
       resource_attrs, scope_name, flags, source, cast(integration_id AS STRING)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name NOT IN ('ket', 'ket.product') AND coalesce(source, '') != 'krm'
ORDER BY ts DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 200
-- to = 1793528100000

