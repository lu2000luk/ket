WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toTimeZone(toDateTime64(toDate({p0:String}), 3, {tz:String}), 'UTC') AS from_ts,
     least(toTimeZone(addDays(toDateTime64(toDate({p1:String}), 3, {tz:String}), 1), 'UTC'), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT if(rk <= 1, bd, '$other') AS bdv,
       [toUInt64(sum(c1)), toUInt64(sum(c2))] AS counts,
       [if(sum(c2) = 0, NULL, sum(s2) / sum(c2))] AS avg_t,
       [if(sum(c2) = 0, NULL, quantileIfMerge(0.5)(q2))] AS med_t
FROM (
  SELECT bd, row_number() OVER (ORDER BY countIf(level >= 1) DESC, bd ASC) AS rk,
         countIf(level >= 1) AS c1, countIf(level >= 2) AS c2,
         sumIf(d2, level >= 2) AS s2, quantileIfState(0.5)(d2, level >= 2) AS q2
  FROM (
    SELECT bd, level,
           (toInt64(times[2]) - toInt64(times[1])) / 1000 AS d2
    FROM (SELECT u, '' AS bd, level AS level, times AS times FROM (SELECT u, level, times, b_first AS b0 FROM (SELECT *, arrayCount(c -> notEmpty(c.2), st) AS level, st[level].2 AS times FROM (      SELECT u, arg_min(bv, ts) FILTER (WHERE bitTest(m, 0)) AS b_first, arraySort(groupArray((toUInt64(toUnixTimestamp64Milli(ts)), m))) AS evs,
        list_reduce(evs, lambda acc, x: [(if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1)), if(notEmpty((if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1)))), (if(bitTest(tupleElement(x, 2), 0), [tupleElement(x, 1)], tupleElement(acc[1], 1))), tupleElement(acc[1], 2))), (if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1)), if(notEmpty((if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1)))), (if(bitTest(tupleElement(x, 2), 1) AND notEmpty(tupleElement(acc[1], 1)) AND tupleElement(x, 1) <= tupleElement(acc[1], 1)[1] + 86400000, arrayPushBack(tupleElement(acc[1], 1), tupleElement(x, 1)), tupleElement(acc[2], 1))), tupleElement(acc[2], 2)))], list_transform(range(2), lambda _s: row(CAST([] AS UBIGINT[]), CAST([] AS UBIGINT[])))) AS st
      FROM (        SELECT ket_canon(user_id) AS u, ts, toUInt32(if((event = {p2:String} AND ts < to_ts), 1, 0) + if(event = {p3:String}, 2, 0)) AS m, '' AS bv
        FROM (SELECT * FROM ket.events WHERE hash(distinct_id) % 10000 < 1000)
        WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(86400000)
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0
          AND ket_canon(user_id) IN (SELECT ket_canon(user_id) FROM (SELECT * FROM ket.events WHERE hash(distinct_id) % 10000 < 1000) WHERE env_id = {env:UUID}
      AND ts >= from_ts
      AND ts < to_ts + toIntervalMillisecond(86400000)
      AND event IN ({p2:String}, {p3:String})
      AND is_bot = 0 AND (event = {p2:String} AND ts < to_ts))
)
      GROUP BY u
      HAVING countIf(bitTest(m, 0)) > 0
))))
  )
  GROUP BY bd
)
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
