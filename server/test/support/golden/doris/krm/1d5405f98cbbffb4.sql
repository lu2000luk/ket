SELECT metric, cast(monitor_id AS STRING), cast(series_hash AS STRING), max_by(to_json(labels), ts),
       cast(unix_timestamp(max(ts)) * 1000 AS BIGINT), max_by(value, ts)
FROM ket.krm_samples
WHERE env_id = {env:UUID} AND ts >= from_millisecond({since:Int64}) AND metric LIKE {pat:String} AND monitor_id IN ({mon0:UUID})
GROUP BY metric, monitor_id, series_hash
ORDER BY metric, monitor_id, series_hash
LIMIT 200000

-- env = "00000000-0000-0000-0000-000000000001"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- pat = "process.%"
-- since = 1796000000000

