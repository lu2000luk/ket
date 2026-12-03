WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 7) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     date_trunc('hour', from_ts) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT r, c, toFloat64(sum(v0)) AS s0
FROM (
  SELECT o, r, c, if(countIf(k0) = 0, 0, toFloat64(countIf(k0))) AS v0
  FROM (
  SELECT toDayOfWeek(ts, 0, {tz:String}) AS r, toHour(ts, {tz:String}) AS c, intDiv(toUnixTimestamp(ts) + 1800, 3600) AS o, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= from_ts
        AND ts < to_ts
  ) GROUP BY o, r, c
) GROUP BY CUBE(r, c)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "view"
-- tz = "Asia/Kolkata"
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
-- setting group_by_use_nulls = 1
