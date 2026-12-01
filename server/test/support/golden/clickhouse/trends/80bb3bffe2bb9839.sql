WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 30), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toStartOfDay(from_ts, {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT s, bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, v
FROM (
  SELECT s, bd, b, v FROM (
  SELECT toUInt8(0) AS s, if(if(os = '', '$none', os) IN (SELECT if(os = '', '$none', os) AS bdv FROM ket.events WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= from_ts
    AND ts < to_ts
    AND is_bot = 0
    GROUP BY bdv ORDER BY toNullable(toFloat64(count())) DESC NULLS LAST, bdv ASC LIMIT 10
), if(os = '', '$none', os), '$other') AS bd, toStartOfDay(ts, {tz:String}) AS b, toNullable(toFloat64(count())) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= from_ts
    AND ts < to_ts
    AND is_bot = 0
  GROUP BY bd, b

  )
  ORDER BY s, bd, b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 DAY
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "signup"
-- tz = "Europe/Rome"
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
