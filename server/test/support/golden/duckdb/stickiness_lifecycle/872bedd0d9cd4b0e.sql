WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 30) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill,
     toUInt64(CAST(date_diff('day', DATE '1970-01-01', CAST(timezone({tz:String}, CAST(to_ts - toIntervalMillisecond(1) AS TIMESTAMP) AT TIME ZONE 'UTC') AS DATE)) AS BIGINT) - CAST(date_diff('day', DATE '1970-01-01', CAST(timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC') AS DATE)) AS BIGINT) + 1) AS n_int
SELECT s, bd, n, ks, vs FROM (
  SELECT toUInt8(0) AS s, bd, n_int AS n, h.1 AS ks, h.2 AS vs FROM (
    SELECT '' AS bd, row(coalesce(map_keys(histogram(c)), []), coalesce(map_values(histogram(c)), [])) AS h FROM (
      SELECT ket_canon(user_id) AS u, '' AS bd, toUInt64(count(DISTINCT CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP))) AS c
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
            AND ts >= from_ts AND ts < to_ts AND (event = {p0:String})
      GROUP BY u, bd
    )
    -- one row even when no actor matched
  )

  UNION ALL
  SELECT toUInt8(1) AS s, bd, n_int AS n, h.1 AS ks, h.2 AS vs FROM (
    SELECT '' AS bd, row(coalesce(map_keys(histogram(c)), []), coalesce(map_values(histogram(c)), [])) AS h FROM (
      SELECT ket_canon(user_id) AS u, '' AS bd, toUInt64(count(DISTINCT CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP))) AS c
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
            AND ts >= from_ts AND ts < to_ts AND (event = {p1:String})
      GROUP BY u, bd
    )
    -- one row even when no actor matched
  )

)
ORDER BY s, bd

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "a"
-- p1 = "b"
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
