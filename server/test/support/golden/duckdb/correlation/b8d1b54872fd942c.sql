WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toTimeZone(toDateTime64(toDate({p0:String}), 3, {tz:String}), 'UTC') AS from_ts,
     least(toTimeZone(addDays(toDateTime64(toDate({p1:String}), 3, {tz:String}), 1), 'UTC'), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT bd, k1, k2, s, f, cs, fs, odds, p FROM (
  SELECT *, row_number() OVER (PARTITION BY bd ORDER BY k1 = '' DESC, greatest(odds, 1 / odds) DESC, k1, k2) AS rn
  FROM (
    SELECT bd, k1, k2, s, f, cs, fs, odds,
           erfc(abs(log(odds)) / sqrt(1 / (s + 1) + 1 / (cs - s + 1) + 1 / (f + 1) + 1 / (fs - f + 1)) / sqrt(2)) AS p
    FROM (
      SELECT bd, k1, k2, s, f, cs, fs, ((s + 1) / (cs - s + 1)) / ((f + 1) / (fs - f + 1)) AS odds
      FROM (
        SELECT bd, k1, k2, s, f, max(if(k1 = '', s, 0)) OVER (PARTITION BY bd) AS cs,
               max(if(k1 = '', f, 0)) OVER (PARTITION BY bd) AS fs
        FROM (
          SELECT bd, tupleElement(feat, 1) AS k1, tupleElement(feat, 2) AS k2,
                 countIf(conv = 1) AS s, countIf(conv = 0) AS f
          FROM (
            SELECT o.u AS u, any(o.conv) AS conv, any(o.bd) AS bd,
                   arrayPushFront(groupUniqArrayIf((e.k1, e.k2),
                     e.w = 2 OR (e.w = 1 AND e.t >= o.t0 AND e.t <= o.t1)), ('', '')) AS feats
            FROM (SELECT ket_canon(user_id) AS eu, toUInt64(toUnixTimestamp64Milli(ts)) AS t, toUInt8(1) AS w,
       '0' AS k1, toString(os) AS k2
FROM ket.events
WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(86400000)
      AND is_bot = 0 AND os != ''

UNION ALL
SELECT eu, toUInt64(0) AS t, toUInt8(2) AS w, '1' AS k1, toString(pv) AS k2 FROM (SELECT ket_canon(user_id) AS eu,
       arg_max(if(value_type IN ('string', 'datetime'), json_extract_string(value, '$'), value), version) AS pv,
       arg_max(is_deleted, version) AS del, arg_max(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p4:String}
GROUP BY eu HAVING del = 0 AND vt != 'null'
)) AS e
            RIGHT JOIN (
              SELECT u, if(rk <= 1, bd, '$other') AS bd, conv, t0, t1 FROM (
                SELECT *, dense_rank() OVER (ORDER BY bc DESC, bd ASC) AS rk FROM (
                  SELECT u, bd, toUInt8(level >= 2) AS conv, times[1] AS t0,
                         if(conv = 1, times[2], times[1] + 86400000) AS t1,
                         count() OVER (PARTITION BY bd) AS bc
                  FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, arrayCount(c -> notEmpty(c.2), st) AS level, st[level].2 AS times FROM (      SELECT u, arg_min(bv, ts) FILTER (WHERE bitTest(m, 0)) AS b_first, arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m))) AS evs,
        list_reduce(evs, lambda acc, x: [(if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1)), if(notEmpty((if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1)))), (if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1))), tupleElement(acc[1], 2))), (if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1)), if(notEmpty((if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1)))), (if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1))), tupleElement(acc[2], 2)))], list_transform(range(2), lambda _s: row(CAST([] AS UBIGINT[]), CAST([] AS UBIGINT[])))) AS st
      FROM (        SELECT ket_canon(user_id) AS u, ts, toUInt32(if((event = {p2:String} AND ts < to_ts), 1, 0) + if(event = {p3:String}, 2, 0)) AS m, '' AS bv
        FROM ket.events
        WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(86400000)
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0
          AND ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM ket.events WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(86400000)
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0 AND (event = {p2:String} AND ts < to_ts))
)
      GROUP BY u
      HAVING countIf(bitTest(m, 0)) > 0
))))
                )
              )
            ) AS o ON e.eu = o.u
            GROUP BY u
          )
          CROSS JOIN unnest(feats) AS _aj_feat(feat)
          GROUP BY bd, k1, k2
        )
      )
      WHERE k1 = '' OR s + f >= {p5:UInt64}
    )
  )
  
)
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
