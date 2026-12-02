-- no Doris equivalent: ket_canon
SELECT if(rk <= 1, bd, '$other') AS bdv,
       [cast(sum(c1) AS BIGINT), cast(sum(c2) AS BIGINT)] AS counts,
       [if(sum(c2) = 0, NULL, sum(s2) / sum(c2))] AS avg_t,
       [if(sum(c2) = 0, NULL, percentile_approx_merge(q2))] AS med_t
FROM (
  SELECT bd, row_number() OVER (ORDER BY coalesce(sum(CASE WHEN level >= 1 THEN 1 ELSE 0 END), 0) DESC, bd ASC) AS rk,
         coalesce(sum(CASE WHEN level >= 1 THEN 1 ELSE 0 END), 0) AS c1, coalesce(sum(CASE WHEN level >= 2 THEN 1 ELSE 0 END), 0) AS c2,
         coalesce(sum(CASE WHEN level >= 2 THEN d2 END), 0) AS s2, percentile_approx_state(if(level >= 2, d2, NULL), 0.5) AS q2
  FROM (
    SELECT bd, level,
           (cast(times[2] AS BIGINT) - cast(times[1] AS BIGINT)) / 1000 AS d2
    FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, size(hits) AS level, array_sort(hits) AS times FROM (      SELECT ket_canon(user_id) AS u, '' AS b_first,
        [min(if(event = {p0:String}, cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT), NULL)), min(if(event = {p1:String}, cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT), NULL))] AS firsts, [min_by(if(event = {p0:String}, '', NULL), if(event = {p0:String}, ts, NULL)), min_by(if(event = {p1:String}, '', NULL), if(event = {p1:String}, ts, NULL))] AS bvs,
        array_min(array_filter(t -> t > 0, firsts)) AS anchor,
        array_filter(t -> t > 0 AND t <= anchor + 1209600000, firsts) AS hits
      FROM ket.events
      WHERE env_id = {env:UUID}
      AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
      AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 1209600 SECOND
      AND event IN ({p0:String}, {p1:String})
      AND is_bot = 0
      GROUP BY u
      HAVING anchor > 0 AND anchor < cast(cast(unix_timestamp((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))) * 1000 AS BIGINT) AS BIGINT)
) AS _ket_d1) AS _ket_d2) AS _ket_d3) AS _ket_d4
  ) AS _ket_d5
  GROUP BY bd
) AS _ket_d6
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
