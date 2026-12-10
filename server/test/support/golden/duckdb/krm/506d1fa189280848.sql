SELECT metric, any(kind), any(unit), count(DISTINCT series_hash), count(DISTINCT monitor_id),
       toUnixTimestamp64Milli(max(last_seen))
FROM ket.krm_series
WHERE env_id = {env:UUID} AND last_seen >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND positionCaseInsensitiveUTF8(metric, {q:String}) > 0
GROUP BY metric ORDER BY metric LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- q = "cpu"
-- since = 1796000000000

