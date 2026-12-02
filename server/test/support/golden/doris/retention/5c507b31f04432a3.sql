-- no Doris equivalent: ket_canon
SELECT bd, cast(unix_timestamp(c) AS BIGINT) AS ts, concat(date_format(convert_tz(c, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, c, convert_tz(c, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, c, convert_tz(c, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, c, convert_tz(c, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS cohort,
       cast(floor(datediff(date_trunc(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT) - cast(floor(datediff(date_trunc(convert_tz(c, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT) + 1 AS started, cnt
FROM (
  SELECT k.bd AS bd, g.c AS c, ifnull(f.cnt, []) AS cnt
  FROM (SELECT DISTINCT bd FROM (SELECT bd, c, sum_foreach(hits) AS cnt FROM (
    SELECT bd, struct_element(st, 2) AS c, array_map(k -> cast(k = 0 OR bitmap_contains(rets, cast(struct_element(st, 1) + k AS BIGINT)) AS BIGINT), array_range(8)) AS hits
    FROM (
      SELECT ket_canon(user_id) AS u,
      min(if((event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String})), ts, NULL)) AS first,
      '' AS bd,
      if(first >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND first < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), [struct(cast(floor(datediff(date_trunc(convert_tz(first, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT), convert_tz(date_trunc(convert_tz(first, 'UTC', {tz:String}), 'week'), {tz:String}, 'UTC'))], []) AS starts,
      bitmap_agg(if((event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d1 WHERE sx = {p4:String})), cast(cast(floor(datediff(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT) AS BIGINT), NULL)) AS rets
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (array_contains({p5:Array(String)}, cast(properties['plan'] AS STRING)))
        AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least(convert_tz((convert_tz((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 'UTC', {tz:String}) + INTERVAL 8 WEEK), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND ((event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String})) OR (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d2 WHERE sx = {p4:String})))
      GROUP BY u
    ) AS _ket_d3 LATERAL VIEW explode(starts) t_st AS st
  ) AS _ket_d4
  GROUP BY bd, c) AS _ket_fk) AS k
  CROSS JOIN (SELECT c FROM (SELECT convert_tz(weeks_add(convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'week'), {tz:String}, 'UTC')), 'UTC', {tz:String}), _ket_i), {tz:String}, 'UTC') AS c FROM (SELECT 1) AS _ket_one LATERAL VIEW explode(array_range(0, timestampdiff(WEEK, convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'week'), {tz:String}, 'UTC')), 'UTC', {tz:String}), convert_tz((cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME)), 'UTC', {tz:String})) + 1)) _ket_g AS _ket_i) AS _ket_gr WHERE c < (cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME))) AS g
  LEFT JOIN (
  SELECT bd, c, sum_foreach(hits) AS cnt FROM (
    SELECT bd, struct_element(st, 2) AS c, array_map(k -> cast(k = 0 OR bitmap_contains(rets, cast(struct_element(st, 1) + k AS BIGINT)) AS BIGINT), array_range(8)) AS hits
    FROM (
      SELECT ket_canon(user_id) AS u,
      min(if((event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String})), ts, NULL)) AS first,
      '' AS bd,
      if(first >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND first < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), [struct(cast(floor(datediff(date_trunc(convert_tz(first, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT), convert_tz(date_trunc(convert_tz(first, 'UTC', {tz:String}), 'week'), {tz:String}, 'UTC'))], []) AS starts,
      bitmap_agg(if((event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d5 WHERE sx = {p4:String})), cast(cast(floor(datediff(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'week'), '1970-01-05') / 7) AS BIGINT) AS BIGINT), NULL)) AS rets
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (array_contains({p5:Array(String)}, cast(properties['plan'] AS STRING)))
        AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least(convert_tz((convert_tz((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)), 'UTC', {tz:String}) + INTERVAL 8 WEEK), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND ((event = {p0:String} AND (cast(properties['plan'] AS STRING) = {p1:String})) OR (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS sx,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) AS _ket_d6 WHERE sx = {p4:String})))
      GROUP BY u
    ) AS _ket_d7 LATERAL VIEW explode(starts) t_st AS st
  ) AS _ket_d8
  GROUP BY bd, c
  ) AS f ON f.bd <=> k.bd AND f.c = g.c
  ORDER BY bd, c
) AS _ket_d9
ORDER BY bd, c

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "x'); DROP TABLE events; --"
-- p1 = "x'); DROP TABLE events; --"
-- p2 = "b"
-- p3 = "x'); DROP TABLE events; --"
-- p4 = "x'); DROP TABLE events; --"
-- p5 = ["x'); DROP TABLE events; --"]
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
