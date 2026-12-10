SELECT DISTINCT coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk:String})], '') AS v FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND metric = {metric:String} AND monitor_id IN ({mon0:UUID}) AND positionCaseInsensitiveUTF8(coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk:String})], ''), {q:String}) > 0 AND coalesce(mapValues(labels)[indexOf(mapKeys(labels), {lk:String})], '') != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- lk = "state"
-- metric = "system.cpu.utilization"
-- mon0 = "00000000-0000-0000-0000-000000000002"
-- q = "us"
-- since = 1796000000000

