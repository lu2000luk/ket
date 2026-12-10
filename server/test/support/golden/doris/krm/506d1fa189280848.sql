SELECT metric, any_value(kind), any_value(unit), count(DISTINCT series_hash), count(DISTINCT monitor_id),
       cast(unix_timestamp(max(last_seen)) * 1000 AS BIGINT)
FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen >= from_millisecond({since:Int64}) AND locate(lower({q:String}), lower(metric)) > 0
GROUP BY metric ORDER BY metric LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- q = "cpu"
-- since = 1796000000000

