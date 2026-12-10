SELECT DISTINCT coalesce(map_values(labels)[array_position(map_keys(labels), {lk:String})], '') AS v FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen >= from_millisecond({since:Int64}) AND metric = {metric:String} AND monitor_id IN ({mon0:UUID}) AND locate(lower({q:String}), lower(coalesce(map_values(labels)[array_position(map_keys(labels), {lk:String})], ''))) > 0 AND coalesce(map_values(labels)[array_position(map_keys(labels), {lk:String})], '') != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- lk = "state"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- q = "us"
-- since = 1796000000000

