SELECT cast(env_id AS STRING), cast(monitor_id AS STRING), metric, cast(series_hash AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT),
       to_json(labels), kind, value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples
WHERE ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
ORDER BY env_id, monitor_id, metric, series_hash, ts
LIMIT 50000

-- from = 1796464800000
-- src = 0
-- to = 1796468400000

