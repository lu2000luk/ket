SELECT name, any(kind), any(unit), any(temporality), any(monotonic), groupUniqArray(20)(service_name),
       count(DISTINCT series_hash), toUnixTimestamp64Milli(max(ts))
FROM ket.otel_metrics
WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({since:Int64}, 'UTC') AND positionCaseInsensitiveUTF8(name, {q:String}) > 0
GROUP BY name ORDER BY name LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- q = "http"
-- since = 1793527200000

