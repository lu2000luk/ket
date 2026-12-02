-- no Doris equivalent: ket_canon
SELECT if(rk <= 10, bd, '$other') AS bdv,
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
    FROM (SELECT p.u AS u, if(ifnull(ub.ub_sx, '') = '', '$none', ub.ub_sx) AS bd, level AS level, times AS times
    FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, size(st) AS level, st AS times FROM (      SELECT u, min_by(if((bitand(m, 1) != 0), bv, NULL), if((bitand(m, 1) != 0), ts, NULL)) AS b_first,
        ket_funnel(cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT), cast(m AS BIGINT), cast(1209600000 AS BIGINT), cast(0 AS TINYINT), '4,0') AS st
      FROM (        SELECT ket_canon(user_id) AS u, ts, cast(if((event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String}) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))), 1, 0) + if(event = {p2:String}, 2, 0) + if(event = {p3:String} AND (cast(properties['plan'] AS STRING) = {p4:String}), 4, 0) AS BIGINT) AS m, '' AS bv
        FROM ket.events
        WHERE env_id = {env:UUID}
      AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
      AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 1209600 SECOND
      AND event IN ({p0:String}, {p2:String}, {p3:String})
      AND is_bot = 0
      AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p5:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d1 WHERE array_contains({p6:Array(String)}, sx))
          AND ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM ket.events WHERE env_id = {env:UUID}
      AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
      AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 1209600 SECOND
      AND event IN ({p0:String}, {p2:String}, {p3:String})
      AND is_bot = 0
      AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p5:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d2 WHERE array_contains({p6:Array(String)}, sx)) AND (event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String}) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))))
) AS _ket_d3
      GROUP BY u
      HAVING coalesce(sum(CASE WHEN (bitand(m, 1) != 0) THEN 1 ELSE 0 END), 0) > 0
) AS _ket_d4) AS _ket_d5) AS p LEFT JOIN (SELECT ket_canon(user_id) AS ub_u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS ub_sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p7:String}
GROUP BY ub_u HAVING del = 0 AND vt != 'null'
) AS ub ON p.u = ub.ub_u
) AS _ket_d6
  ) AS _ket_d7
  GROUP BY bd
) AS _ket_d8
GROUP BY bdv
ORDER BY bdv = '$other', sum(c1) DESC, bdv

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "x'); DROP TABLE events; --"
-- p1 = "x'); DROP TABLE events; --"
-- p2 = "b"
-- p3 = "x'); DROP TABLE events; --"
-- p4 = "x'); DROP TABLE events; --"
-- p5 = "x'); DROP TABLE events; --"
-- p6 = ["x'); DROP TABLE events; --"]
-- p7 = "x'); DROP TABLE events; --"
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
