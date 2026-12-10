SELECT cast(monitor_id AS STRING), cast(series_hash AS STRING), metric, to_json(labels), kind, unit,
       cast(unix_timestamp(first_seen) * 1000 AS BIGINT), cast(unix_timestamp(last_seen) * 1000 AS BIGINT)
FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen >= from_millisecond({since:Int64}) AND metric = {metric:String} AND monitor_id IN ({mon0:UUID}) AND coalesce(map_values(labels)[array_position(map_keys(labels), {lk0:String})], '') = {lv0:String} AND (monitor_id > {cm:UUID} OR (monitor_id = {cm:UUID} AND series_hash > {ch:UInt64}))
ORDER BY monitor_id, series_hash LIMIT {limit:UInt32}

-- ch = 42
-- cm = "00000000-0000-0000-0000-000000000002"
-- env = "00000000-0000-0000-0000-000000000001"
-- limit = 101
-- lk0 = "state"
-- lv0 = "user"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- since = 1796000000000

