SELECT metric, cast(monitor_id AS STRING), cast(series_hash AS STRING), to_json(labels), cast(unix_timestamp(ts) * 1000 AS BIGINT), value
FROM ket.krm_samples
WHERE env_id = {env:UUID} AND ts >= from_millisecond({since:Int64}) AND metric LIKE {pat:String} AND monitor_id IN ({mon0:UUID})
ORDER BY metric, monitor_id, series_hash, ts
LIMIT 200000

-- env = "00000000-0000-0000-0000-000000000001"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- pat = "process.%"
-- since = 1796000000000

