SELECT cast(monitor_id AS STRING), cast(series_hash AS STRING), to_json(labels), cast(unix_timestamp(ts) * 1000 AS BIGINT), value, v_min, v_max, v_p95, v_count
FROM ket.krm_samples
WHERE env_id = {env:UUID} AND metric = {metric:String} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND monitor_id IN ({mon0:UUID}, {mon1:UUID}) AND coalesce(map_values(labels)[array_position(map_keys(labels), {lk0:String})], '') = {lv0:String} AND coalesce(map_values(labels)[array_position(map_keys(labels), {lk1:String})], '') = {lv1:String}
ORDER BY monitor_id, series_hash, ts
LIMIT 1000000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1796464800000
-- lk0 = "state"
-- lk1 = "cpu"
-- lv0 = "user"
-- lv1 = "total"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- mon1 = "00000000-0000-0000-0000-000000000003"
-- res = 0
-- to = 1796468400000

