SELECT name, any_value(kind), any_value(unit), any_value(temporality), any_value(monotonic), array_slice(collect_set(service_name), 1, 20),
       count(DISTINCT series_hash), cast(unix_timestamp(max(ts)) * 1000 AS BIGINT)
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= from_millisecond({since:Int64}) AND locate(lower({q:String}), lower(name)) > 0
GROUP BY name ORDER BY name LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- q = "http"
-- since = 1793527200000

