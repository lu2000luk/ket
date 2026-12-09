SELECT cast(monitor_id AS STRING), cast(series_hash AS STRING), to_json(labels), cast(unix_timestamp(ts) * 1000 AS BIGINT), value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples
WHERE env_id = {env:UUID} AND metric = {metric:String} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64})
ORDER BY monitor_id, series_hash, ts
LIMIT 1000000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796464800000
-- metric = "system.cpu.utilization"
-- res = 0
-- to = 1796468400000

