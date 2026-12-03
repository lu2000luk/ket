SELECT r, c, cast(sum(v0) AS DOUBLE) AS s0
FROM (
  SELECT o, r, c, if(coalesce(sum(CASE WHEN k0 THEN 1 ELSE 0 END), 0) = 0, 0, cast(coalesce(sum(CASE WHEN k0 THEN 1 ELSE 0 END), 0) AS DOUBLE)) AS v0
  FROM (
  SELECT (weekday(convert_tz(ts, 'UTC', {tz:String})) + 1) AS r, hour(convert_tz(ts, 'UTC', {tz:String})) AS c, ((cast(unix_timestamp(ts) AS BIGINT) + 1800) DIV (3600)) AS o, (1 = 1) AS k0
  FROM ket.events
  WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND event = {p0:String}
        AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 7), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
        AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
  ) AS _ket_d1 GROUP BY o, r, c
) AS _ket_d2 GROUP BY CUBE(r, c)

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
