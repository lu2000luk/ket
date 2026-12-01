-- no Doris equivalent: ket_canon
SELECT s, bd, n, ks, vs FROM (
  SELECT cast(0 AS TINYINT) AS s, bd, (cast(datediff(date(convert_tz((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) - INTERVAL 1 MILLISECOND, 'UTC', {tz:String})), '1970-01-01') - datediff(date(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String})), '1970-01-01') + 1 AS BIGINT)) AS n, struct_element(h, 1) AS ks, struct_element(h, 2) AS vs FROM (
    SELECT '' AS bd, struct(array_sort(collect_set(c)), array_map(_ket_k -> array_sum(array_map((_ket_x, _ket_y) -> if(_ket_x = _ket_k, _ket_y, 0), collect_list(c), collect_list(cast(1 AS BIGINT)))), array_sort(collect_set(c)))) AS h FROM (
      SELECT ket_canon(user_id) AS u, '' AS bd, cast(count(DISTINCT convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AS BIGINT) AS c
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
            AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND (event = {p0:String})
      GROUP BY u, bd
    ) AS _ket_d1
    -- one row even when no actor matched
  ) AS _ket_d3

  UNION ALL
  SELECT cast(1 AS TINYINT) AS s, bd, (cast(datediff(date(convert_tz((least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) - INTERVAL 1 MILLISECOND, 'UTC', {tz:String})), '1970-01-01') - datediff(date(convert_tz((cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))), 'UTC', {tz:String})), '1970-01-01') + 1 AS BIGINT)) AS n, struct_element(h, 1) AS ks, struct_element(h, 2) AS vs FROM (
    SELECT '' AS bd, struct(array_sort(collect_set(c)), array_map(_ket_k -> array_sum(array_map((_ket_x, _ket_y) -> if(_ket_x = _ket_k, _ket_y, 0), collect_list(c), collect_list(cast(1 AS BIGINT)))), array_sort(collect_set(c)))) AS h FROM (
      SELECT ket_canon(user_id) AS u, '' AS bd, cast(count(DISTINCT convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC')) AS BIGINT) AS c
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
            AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 30), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND (event = {p1:String})
      GROUP BY u, bd
    ) AS _ket_d2
    -- one row even when no actor matched
  ) AS _ket_d4

) AS _ket_d5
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
