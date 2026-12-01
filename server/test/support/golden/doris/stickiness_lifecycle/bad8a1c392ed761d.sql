-- no Doris equivalent: ket_canon
SELECT bd, cast(unix_timestamp(b) AS BIGINT) AS ts, concat(date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS bucket,
       c_new, c_ret, c_res, c_dor, cast(b = (convert_tz(date_trunc(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AS TINYINT) AS running
FROM (
  SELECT k.bd AS bd, g.b AS b, ifnull(f.c_new, cast(0 AS BIGINT)) AS c_new, ifnull(f.c_ret, cast(0 AS BIGINT)) AS c_ret, ifnull(f.c_res, cast(0 AS BIGINT)) AS c_res, ifnull(f.c_dor, cast(0 AS BIGINT)) AS c_dor
  FROM (SELECT DISTINCT bd FROM (SELECT bd, struct_element(st, 1) AS b, coalesce(sum(CASE WHEN struct_element(st, 2) = 1 THEN 1 ELSE 0 END), 0) AS c_new, coalesce(sum(CASE WHEN struct_element(st, 2) = 2 THEN 1 ELSE 0 END), 0) AS c_ret,
         coalesce(sum(CASE WHEN struct_element(st, 2) = 3 THEN 1 ELSE 0 END), 0) AS c_res, coalesce(sum(CASE WHEN struct_element(st, 2) = 4 THEN 1 ELSE 0 END), 0) AS c_dor
  FROM (
    SELECT bd, array_concat(array_map(x -> struct(x, if(x = fb, 1, if(array_contains(bs, convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) - INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 2, 3))), array_filter(x -> x >= (convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), bs)), array_map(x -> struct(convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC'), 4), array_filter(x -> convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') >= (convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AND convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND NOT array_contains(bs, convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), bs))) AS sts
    FROM (
      SELECT u, array_distinct(array_flatten(collect_list(ab))) AS bs, convert_tz(date_trunc(convert_tz(min(first), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS fb,
             any_value(if(bd0 != '', bd0, NULL)) AS bd
      FROM (
        SELECT ket_canon(user_id) AS u, collect_set(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AS ab,
               min(ts) AS first, any_value('') AS bd0
        FROM ket.events
        WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (cast(properties['plan'] AS STRING) = {p0:String})
              AND ts >= ((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) - INTERVAL 1 DAY) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND (event = {p1:String} AND (cast(properties['plan'] AS STRING) = {p2:String}))
        GROUP BY u
        UNION ALL
        -- the typed empty array keeps both branches' columns the same type
        SELECT ket_canon(user_id) AS u, collect_set(if(0, convert_tz(date_trunc(convert_tz(first_seen, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC'), NULL)) AS ab,
               min(first_seen) AS first, '' AS bd0
        FROM ket.users
        WHERE env_id = {env:UUID} AND first_seen < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        GROUP BY u
      ) AS _ket_d1
      GROUP BY u
      HAVING (size(bs) > 0)
    ) AS _ket_d2
  ) AS _ket_d3
  LATERAL VIEW explode(sts) t_st AS st
  GROUP BY bd, b) AS _ket_fk) AS k
  CROSS JOIN (SELECT b FROM (SELECT convert_tz(days_add(convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 'UTC', {tz:String}), _ket_i), {tz:String}, 'UTC') AS b FROM (SELECT 1) AS _ket_one LATERAL VIEW explode(array_range(0, timestampdiff(DAY, convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 'UTC', {tz:String}), convert_tz((cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME)), 'UTC', {tz:String})) + 1)) _ket_g AS _ket_i) AS _ket_gr WHERE b < (cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME))) AS g
  LEFT JOIN (
  SELECT bd, struct_element(st, 1) AS b, coalesce(sum(CASE WHEN struct_element(st, 2) = 1 THEN 1 ELSE 0 END), 0) AS c_new, coalesce(sum(CASE WHEN struct_element(st, 2) = 2 THEN 1 ELSE 0 END), 0) AS c_ret,
         coalesce(sum(CASE WHEN struct_element(st, 2) = 3 THEN 1 ELSE 0 END), 0) AS c_res, coalesce(sum(CASE WHEN struct_element(st, 2) = 4 THEN 1 ELSE 0 END), 0) AS c_dor
  FROM (
    SELECT bd, array_concat(array_map(x -> struct(x, if(x = fb, 1, if(array_contains(bs, convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) - INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 2, 3))), array_filter(x -> x >= (convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), bs)), array_map(x -> struct(convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC'), 4), array_filter(x -> convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') >= (convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AND convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND NOT array_contains(bs, convert_tz(date_trunc(convert_tz(convert_tz((convert_tz(x, 'UTC', {tz:String}) + INTERVAL 1 DAY), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), bs))) AS sts
    FROM (
      SELECT u, array_distinct(array_flatten(collect_list(ab))) AS bs, convert_tz(date_trunc(convert_tz(min(first), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS fb,
             any_value(if(bd0 != '', bd0, NULL)) AS bd
      FROM (
        SELECT ket_canon(user_id) AS u, collect_set(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AS ab,
               min(ts) AS first, any_value('') AS bd0
        FROM ket.events
        WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (cast(properties['plan'] AS STRING) = {p0:String})
              AND ts >= ((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) - INTERVAL 1 DAY) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND (event = {p1:String} AND (cast(properties['plan'] AS STRING) = {p2:String}))
        GROUP BY u
        UNION ALL
        -- the typed empty array keeps both branches' columns the same type
        SELECT ket_canon(user_id) AS u, collect_set(if(0, convert_tz(date_trunc(convert_tz(first_seen, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC'), NULL)) AS ab,
               min(first_seen) AS first, '' AS bd0
        FROM ket.users
        WHERE env_id = {env:UUID} AND first_seen < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
        GROUP BY u
      ) AS _ket_d4
      GROUP BY u
      HAVING (size(bs) > 0)
    ) AS _ket_d5
  ) AS _ket_d6
  LATERAL VIEW explode(sts) t_st AS st
  GROUP BY bd, b
  ) AS f ON f.bd <=> k.bd AND f.b = g.b
  ORDER BY bd, b
) AS _ket_d7
ORDER BY bd, b

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "x'); DROP TABLE events; --"
-- p1 = "x'); DROP TABLE events; --"
-- p2 = "x'); DROP TABLE events; --"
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
