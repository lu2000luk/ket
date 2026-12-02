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
    FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, size(st) AS level, st AS times FROM (      SELECT u, min_by(if((bitand(m, 1) != 0), bv, NULL), if((bitand(m, 1) != 0), ts, NULL)) AS b_first,
        ket_funnel(cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT), cast(m AS BIGINT), cast(86400000 AS BIGINT), cast(0 AS TINYINT), '0,0') AS st
      FROM (        SELECT ket_canon(user_id) AS u, ts, cast(if((event = {p2:String} AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))), 1, 0) + if(event = {p3:String}, 2, 0) AS BIGINT) AS m, '' AS bv
        FROM (SELECT * FROM ket.events WHERE pmod(murmur_hash3_64(distinct_id), 10000) < 1000) AS events
        WHERE env_id = {env:UUID}
      AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC'))
      AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 86400 SECOND
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0
          AND ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM (SELECT * FROM ket.events WHERE pmod(murmur_hash3_64(distinct_id), 10000) < 1000) AS events WHERE env_id = {env:UUID}
      AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC'))
      AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 86400 SECOND
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0 AND (event = {p2:String} AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))))
) AS _ket_d1
      GROUP BY u
      HAVING coalesce(sum(CASE WHEN (bitand(m, 1) != 0) THEN 1 ELSE 0 END), 0) > 0
) AS _ket_d2) AS _ket_d3) AS _ket_d4) AS _ket_d5
  ) AS _ket_d6
  GROUP BY bd
) AS _ket_d7
GROUP BY bdv
ORDER BY bdv = '$other', sum(c1) DESC, bdv

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "2026-03-01"
-- p1 = "2026-03-07"
-- p2 = "c_a"
-- p3 = "c_b"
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
