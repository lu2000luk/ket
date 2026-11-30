-- no Doris equivalent: ket_canon
SELECT s, bd, cast(unix_timestamp(b) AS BIGINT) AS ts, concat(date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS bucket, v
FROM (
  SELECT k.s AS s, k.bd AS bd, g.b AS b, f.v AS v
  FROM (SELECT DISTINCT s, bd FROM (SELECT s, bd, b, v FROM (
  SELECT cast(0 AS TINYINT) AS s, '' AS bd, convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS b, cast(count(*) AS DOUBLE) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
    AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
    AND is_bot = 0
  GROUP BY bd, b

  UNION ALL
  SELECT cast(1 AS TINYINT) AS s, '' AS bd, convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS b, cast(approx_count_distinct(ket_canon(user_id)) AS DOUBLE) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p1:String}
    AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
    AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
    AND is_bot = 0
  GROUP BY bd, b

  ) AS _ket_d1) AS _ket_fk) AS k
  CROSS JOIN (SELECT b FROM (SELECT convert_tz(days_add(convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 'UTC', {tz:String}), _ket_i), {tz:String}, 'UTC') AS b FROM (SELECT 1) AS _ket_one LATERAL VIEW explode(array_range(0, timestampdiff(DAY, convert_tz((convert_tz(date_trunc(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')), 'UTC', {tz:String}), convert_tz((cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME)), 'UTC', {tz:String})) + 1)) _ket_g AS _ket_i) AS _ket_gr WHERE b < (cast((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 999 MILLISECOND AS DATETIME))) AS g
  LEFT JOIN (
  SELECT s, bd, b, v FROM (
  SELECT cast(0 AS TINYINT) AS s, '' AS bd, convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS b, cast(count(*) AS DOUBLE) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
    AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
    AND is_bot = 0
  GROUP BY bd, b

  UNION ALL
  SELECT cast(1 AS TINYINT) AS s, '' AS bd, convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS b, cast(approx_count_distinct(ket_canon(user_id)) AS DOUBLE) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p1:String}
    AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
    AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
    AND is_bot = 0
  GROUP BY bd, b

  ) AS _ket_d2
  ) AS f ON f.s <=> k.s AND f.bd <=> k.bd AND f.b = g.b
  ORDER BY s, bd, b
) AS _ket_d3
ORDER BY s, bd, b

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
