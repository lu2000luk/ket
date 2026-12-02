WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 30), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toDateTime(toStartOfWeek(from_ts, 1, {tz:String}), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill,
     from_fill - INTERVAL 1 WEEK AS read_from,
     toDateTime(toStartOfWeek(now_ts, 1, {tz:String}), {tz:String}) AS run_b
SELECT bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
       c_new, c_ret, c_res, c_dor, toUInt8(b = run_b) AS running
FROM (
  SELECT bd, toTimeZone(st.1, {tz:String}) AS b, countIf(st.2 = 1) AS c_new, countIf(st.2 = 2) AS c_ret,
         countIf(st.2 = 3) AS c_res, countIf(st.2 = 4) AS c_dor
  FROM (
    SELECT bd, arrayConcat(
             arrayMap(x -> (x, if(x = fb, 1, if(has(bs, toDateTime(toStartOfWeek(toTimeZone(x, {tz:String}) - INTERVAL 1 WEEK, 1, {tz:String}), {tz:String})), 2, 3))),
                      arrayFilter(x -> x >= from_fill, bs)),
             arrayMap(x -> (toDateTime(toStartOfWeek(toTimeZone(x, {tz:String}) + INTERVAL 1 WEEK, 1, {tz:String}), {tz:String}), 4),
                      arrayFilter(x -> toDateTime(toStartOfWeek(toTimeZone(x, {tz:String}) + INTERVAL 1 WEEK, 1, {tz:String}), {tz:String}) >= from_fill AND toDateTime(toStartOfWeek(toTimeZone(x, {tz:String}) + INTERVAL 1 WEEK, 1, {tz:String}), {tz:String}) < to_ts AND NOT has(bs, toDateTime(toStartOfWeek(toTimeZone(x, {tz:String}) + INTERVAL 1 WEEK, 1, {tz:String}), {tz:String})), bs))
           ) AS sts
    FROM (
      SELECT u, groupUniqArrayArray(ab) AS bs, toDateTime(toStartOfWeek(min(first), 1, {tz:String}), {tz:String}) AS fb,
             anyIf(bd0, bd0 != '') AS bd
      FROM (
        SELECT ket_canon(user_id) AS u, groupUniqArray(toDateTime(toStartOfWeek(ts, 1, {tz:String}), {tz:String})) AS ab,
               min(ts) AS first, any('') AS bd0
        FROM ket.events
        WHERE env_id = {env:UUID}
        AND is_bot = 0
              AND ts >= read_from AND ts < to_ts AND (event = {p0:String})
        GROUP BY u
        UNION ALL
        -- the typed empty array keeps both branches' columns the same type
        SELECT ket_canon(user_id) AS u, groupUniqArrayIf(toDateTime(toStartOfWeek(first_seen, 1, {tz:String}), {tz:String}), 0) AS ab,
               min(first_seen) AS first, '' AS bd0
        FROM ket.users
        WHERE env_id = {env:UUID} AND first_seen < to_ts
        GROUP BY u
      )
      GROUP BY u
      HAVING notEmpty(bs)
    )
  )
  ARRAY JOIN sts AS st
  GROUP BY bd, b
  ORDER BY bd, b WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 WEEK
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "open"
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
