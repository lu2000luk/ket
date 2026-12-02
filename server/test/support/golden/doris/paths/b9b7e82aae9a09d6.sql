-- no Doris equivalent: ket_canon
SELECT k, lvl, s, d, cast(sum(c) AS BIGINT) AS cnt, cast(sum(dc) AS BIGINT) AS dc FROM (
  SELECT k, lvl, if(rk <= 3, src, '$other') AS s, if(rk <= 3 OR k = 0, dst, '$other') AS d, c, dc
  FROM (
    SELECT k, lvl, src, dst, c, dc,
           row_number() OVER (PARTITION BY k, lvl ORDER BY c DESC, src, dst) AS rk
    FROM (
      SELECT struct_element(x, 1) AS k, struct_element(x, 2) AS lvl, struct_element(x, 3) AS src, struct_element(x, 4) AS dst, count(*) AS c, sum(struct_element(x, 5)) AS dc
      FROM (
        SELECT x
        FROM (
          SELECT array_slice(f, 1, array_position(f, {p1:String})) AS c, array_slice(c, 1, 20) AS p FROM (
            SELECT d, f0 AS f, ft0 AS ft FROM (
              SELECT d, array_slice(d, array_position(d, {p0:String})) AS f0, array_slice(dt, array_position(d, {p0:String})) AS ft0 FROM (
                SELECT array_map(x -> struct_element(x, 2), a) AS d, array_map(x -> struct_element(x, 1), a) AS dt
                FROM (
                  -- consecutive repeats collapse to their first event
                  SELECT array_filter((x, i) -> i = 1 OR struct_element(x, 2) != struct_element(a0[i - 1], 2), a0, array_enumerate(a0)) AS a
                  FROM (
                    SELECT array_slice(array_sort(collect_list(struct(t, lbl))), 1, 1000) AS a0
                    FROM (
                      SELECT cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT) AS t, session_id, if(session_id = '00000000-0000-0000-0000-000000000000', ket_canon(user_id), '00000000-0000-0000-0000-000000000000') AS u, CASE WHEN event = '$pageview' THEN concat('p:', pathname) WHEN event = '$screen' THEN concat('s:', cast(screen_name AS STRING)) ELSE concat('e:', cast(event AS STRING)) END AS lbl
                      FROM ket.events
                      WHERE env_id = {env:UUID}
                    AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 7), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)))
                    AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))
                    AND is_bot = 0
                    ) AS _ket_d1
                    WHERE lbl != ''
                    GROUP BY session_id, u
                  ) AS _ket_d2
                ) AS _ket_d3
              ) AS _ket_d4
            ) AS _ket_d5
            WHERE array_contains(d, {p0:String}) AND array_contains(f, {p1:String})
          ) AS _ket_d6
        ) AS _ket_d8
       LATERAL VIEW explode(array_concat(array_map(i -> struct(cast(0 AS TINYINT), cast(i AS BIGINT), p[i], '', cast(i = size(p) AND size(p) = size(c) AS TINYINT)), array_range(1, size(p) + 1)), array_map(i -> struct(cast(1 AS TINYINT), cast(i AS BIGINT), p[i], p[i + 1], cast(0 AS TINYINT)), array_range(1, size(p))))) _ket_lv7 AS x ) AS _ket_d9
      GROUP BY k, lvl, src, dst
      
    ) AS _ket_d10
  ) AS _ket_d11
) AS _ket_d12
GROUP BY k, lvl, s, d
ORDER BY k, lvl, s = '$other', cnt DESC, s, d

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "e:x'); DROP TABLE events; --"
-- p1 = "p:/b"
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
