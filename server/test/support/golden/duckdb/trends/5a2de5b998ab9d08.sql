WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(date_trunc('hour', subtractHours(toTimeZone(now_ts, {tz:String}), 2)), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('minute', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT s, bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, v
FROM (
WITH _fill AS (
  SELECT s, bd, b, v FROM (
  SELECT toUInt8(0) AS s, '' AS bd, date_trunc('minute', ts) AS b, toNullable(toFloat64(count())) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= from_ts
    AND ts < to_ts
    AND is_bot = 0
  GROUP BY bd, b

  )
)
SELECT * FROM _fill
UNION ALL BY NAME
SELECT k.*, g.b, NULL AS v FROM (SELECT DISTINCT s, bd FROM _fill UNION ALL SELECT toUInt8(0) AS s, '' AS bd WHERE NOT EXISTS (SELECT 1 FROM _fill)) k CROSS JOIN (SELECT unnest(range(from_fill, to_fill, INTERVAL 1 MINUTE)) AS b) g
WHERE NOT EXISTS (SELECT 1 FROM _fill f WHERE f.b = g.b AND f.s IS NOT DISTINCT FROM k.s AND f.bd IS NOT DISTINCT FROM k.bd)
ORDER BY s, bd, b
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "signup"
-- tz = "UTC"
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
