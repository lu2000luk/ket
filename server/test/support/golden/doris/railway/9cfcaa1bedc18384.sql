SELECT cast(env_id AS STRING), cast(monitor_id AS STRING), metric, cast(series_hash AS STRING), cast(unix_timestamp(ts) * 1000 AS BIGINT),
       to_json(labels), kind, v_min, v_max, v_sum, v_count, v_first, v_last, v_p95, approx, to_json(hist), hist_offset
FROM ket.krm_rollups
WHERE ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND env_id = {env:UUID} AND monitor_id = {mon:UUID} AND res = {src:UInt32}
ORDER BY env_id, monitor_id, metric, series_hash, ts
LIMIT 50000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796443200000
-- mon = "00000000-0000-0000-0000-000000000003"
-- src = 3600
-- to = 1796464800000

