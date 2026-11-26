WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 30) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT if(rk <= 1, bd, '$other') AS bdv,
       [toUInt64(sum(c1)), toUInt64(sum(c2))] AS counts,
       [if(sum(c2) = 0, NULL, sum(s2) / sum(c2))] AS avg_t,
       [if(sum(c2) = 0, NULL, quantileIfMerge(0.5)(q2))] AS med_t
FROM (
  SELECT bd, row_number() OVER (ORDER BY countIf(level >= 1) DESC, bd ASC) AS rk,
         countIf(level >= 1) AS c1, countIf(level >= 2) AS c2,
         sumIf(d2, level >= 2) AS s2, quantileIfState(0.5)(d2, level >= 2) AS q2
  FROM (
    SELECT bd, level,
           (toInt64(times[2]) - toInt64(times[1])) / 1000 AS d2
    FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, length(hits) AS level, arraySort(hits) AS times FROM (      SELECT ket_canon(user_id) AS u, '' AS b_first,
        [minIf(toUInt64(toUnixTimestamp64Milli(ts)), event = {p0:String}), minIf(toUInt64(toUnixTimestamp64Milli(ts)), event = {p1:String})] AS firsts, [arg_min('', ts) FILTER (WHERE event = {p0:String}), arg_min('', ts) FILTER (WHERE event = {p1:String})] AS bvs,
        arrayMin(arrayFilter(t -> t > 0, firsts)) AS anchor,
        arrayFilter(t -> t > 0 AND t <= anchor + 1209600000, firsts) AS hits
      FROM ket.events
      WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(1209600000)
      AND event IN ({p0:String}, {p1:String})
      AND is_bot = 0
      GROUP BY u
      HAVING anchor > 0 AND anchor < toUInt64(toUnixTimestamp64Milli(to_ts))
))))
  )
  GROUP BY bd
)
GROUP BY bdv
ORDER BY bdv = '$other', sum(c1) DESC, bdv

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
