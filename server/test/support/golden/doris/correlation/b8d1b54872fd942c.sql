-- no Doris equivalent: ket_canon
SELECT bd, k1, k2, s, f, cs, fs, odds, p FROM (
  SELECT *, row_number() OVER (PARTITION BY bd ORDER BY k1 = '' DESC, greatest(odds, 1 / odds) DESC, k1, k2) AS rn
  FROM (
    SELECT bd, k1, k2, s, f, cs, fs, odds,
           if(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2) >= 0, ((1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (0.254829592 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (-0.284496736 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (1.421413741 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (-1.453152027 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * 1.061405429)))) * exp(-(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)) * (abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))), 2 - ((1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (0.254829592 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (-0.284496736 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (1.421413741 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * (-1.453152027 + (1 / (1 + 0.3275911 * abs(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)))) * 1.061405429)))) * exp(-(abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)) * (abs(ln(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2))))) AS p
    FROM (
      SELECT bd, k1, k2, s, f, cs, fs, ((s + 1) / (cs - s + 1)) / ((f + 1) / (fs - f + 1)) AS odds
      FROM (
        SELECT bd, k1, k2, s, f, max(if(k1 = '', s, 0)) OVER (PARTITION BY bd) AS cs,
               max(if(k1 = '', f, 0)) OVER (PARTITION BY bd) AS fs
        FROM (
          SELECT bd, struct_element(feat, 1) AS k1, struct_element(feat, 2) AS k2,
                 coalesce(sum(CASE WHEN conv = 1 THEN 1 ELSE 0 END), 0) AS s, coalesce(sum(CASE WHEN conv = 0 THEN 1 ELSE 0 END), 0) AS f
          FROM (
            SELECT o.u AS u, any_value(o.conv) AS conv, any_value(o.bd) AS bd,
                   array_pushfront(collect_set(if(e.w = 2 OR (e.w = 1 AND e.t >= o.t0 AND e.t <= o.t1), struct(e.k1, e.k2), NULL)), struct('', '')) AS feats
            FROM (SELECT ket_canon(user_id) AS eu, cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT) AS t, cast(1 AS TINYINT) AS w,
       '0' AS k1, cast(os AS STRING) AS k2
FROM ket.events
WHERE env_id = {env:UUID}
      AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC'))
      AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 86400 SECOND
      AND is_bot = 0 AND os != ''

UNION ALL
SELECT eu, cast(0 AS BIGINT) AS t, cast(2 AS TINYINT) AS w, '1' AS k1, cast(pv AS STRING) AS k2 FROM (SELECT ket_canon(user_id) AS eu,
       max_by(if(value_type IN ('string', 'datetime'), json_unquote(value), value), version) AS pv,
       max_by(is_deleted, version) AS del, max_by(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p4:String}
GROUP BY eu HAVING del = 0 AND vt != 'null'
) AS _ket_d1) AS e
            RIGHT JOIN (
              SELECT u, if(rk <= 1, bd, '$other') AS bd, conv, t0, t1 FROM (
                SELECT *, dense_rank() OVER (ORDER BY bc DESC, bd ASC) AS rk FROM (
                  SELECT u, bd, cast(level >= 2 AS TINYINT) AS conv, times[1] AS t0,
                         if(conv = 1, times[2], times[1] + 86400000) AS t1,
                         count(*) OVER (PARTITION BY bd) AS bc
                  FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, size(st) AS level, st AS times FROM (      SELECT u, min_by(if((bitand(m, 1) != 0), bv, NULL), if((bitand(m, 1) != 0), ts, NULL)) AS b_first,
        ket_funnel(cast(cast(unix_timestamp(ts) * 1000 AS BIGINT) AS BIGINT), cast(m AS BIGINT), cast(86400000 AS BIGINT), cast(0 AS TINYINT), '0,0') AS st
      FROM (        SELECT ket_canon(user_id) AS u, ts, cast(if((event = {p2:String} AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))), 1, 0) + if(event = {p3:String}, 2, 0) AS BIGINT) AS m, '' AS bv
        FROM ket.events
        WHERE env_id = {env:UUID}
      AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC'))
      AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 86400 SECOND
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0
          AND ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM ket.events WHERE env_id = {env:UUID}
      AND ts >= (convert_tz(cast(to_date({p0:String}) AS DATETIME(3)), {tz:String}, 'UTC'))
      AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) + INTERVAL 86400 SECOND
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0 AND (event = {p2:String} AND ts < (least(convert_tz(days_add(convert_tz(convert_tz(cast(to_date({p1:String}) AS DATETIME(3)), {tz:String}, 'UTC'), 'UTC', {tz:String}), 1), {tz:String}, 'UTC'), (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND))))
) AS _ket_d2
      GROUP BY u
      HAVING coalesce(sum(CASE WHEN (bitand(m, 1) != 0) THEN 1 ELSE 0 END), 0) > 0
) AS _ket_d3) AS _ket_d4) AS _ket_d5) AS _ket_d6
                ) AS _ket_d7
              ) AS _ket_d8
            ) AS o ON e.eu = o.u
            GROUP BY u
          ) AS _ket_d9
          LATERAL VIEW explode(feats) t_feat AS feat
          GROUP BY bd, k1, k2
        ) AS _ket_d10
      ) AS _ket_d11
      WHERE k1 = '' OR s + f >= {p5:UInt64}
    ) AS _ket_d12
  ) AS _ket_d13
  
) AS _ket_d14
WHERE rn <= 21
ORDER BY bd = '$other', bd, rn

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "2026-03-01"
-- p1 = "2026-03-07"
-- p2 = "c_a"
-- p3 = "c_b"
-- p4 = "plan"
-- p5 = 3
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
