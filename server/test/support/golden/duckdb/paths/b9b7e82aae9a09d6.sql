WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 7) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT k, lvl, s, d, toUInt64(sum(c)) AS cnt, toUInt64(sum(dc)) AS dc FROM (
  SELECT k, lvl, if(rk <= 3, src, '$other') AS s, if(rk <= 3 OR k = 0, dst, '$other') AS d, c, dc
  FROM (
    SELECT k, lvl, src, dst, c, dc,
           row_number() OVER (PARTITION BY k, lvl ORDER BY c DESC, src, dst) AS rk
    FROM (
      SELECT x.1 AS k, x.2 AS lvl, x.3 AS src, x.4 AS dst, count() AS c, sum(x.5) AS dc
      FROM (
        SELECT unnest(arrayConcat(
                 arrayMap(i -> (toUInt8(0), toUInt32(i), p[i], '', toUInt8(i = length(p) AND length(p) = length(c))),
                          range(1, length(p) + 1)),
                 arrayMap(i -> (toUInt8(1), toUInt32(i), p[i], p[i + 1], toUInt8(0)),
                          range(1, length(p))))) AS x
        FROM (
          SELECT arraySlice(f, 1, indexOf(f, {p1:String})) AS c, arraySlice(c, 1, 20) AS p FROM (
            SELECT d, f0 AS f, ft0 AS ft FROM (
              SELECT d, arraySlice(d, indexOf(d, {p0:String})) AS f0, arraySlice(dt, indexOf(d, {p0:String})) AS ft0 FROM (
                SELECT arrayMap(x -> x.2, a) AS d, arrayMap(x -> x.1, a) AS dt
                FROM (
                  -- consecutive repeats collapse to their first event
                  SELECT arrayFilter((x, i) -> i = 1 OR x.2 != a0[i - 1].2, a0, arrayEnumerate(a0)) AS a
                  FROM (
                    SELECT groupArraySorted(1000)((t, lbl)) AS a0
                    FROM (
                      SELECT toUInt64(toUnixTimestamp64Milli(ts)) AS t, session_id, if(session_id = toUUID('00000000-0000-0000-0000-000000000000'), ket_canon(user_id), toUUID('00000000-0000-0000-0000-000000000000')) AS u, multiIf(event = '$pageview', concat('p:', pathname), event = '$screen', concat('s:', toString(screen_name)), concat('e:', toString(event))) AS lbl
                      FROM ket.events
                      WHERE env_id = {env:UUID}
                    AND ts >= from_ts
                    AND ts < to_ts
                    AND is_bot = 0
                    )
                    WHERE lbl != ''
                    GROUP BY session_id, u
                  )
                )
              )
            )
            WHERE has(d, {p0:String}) AND has(f, {p1:String})
          )
        )
      )
      GROUP BY k, lvl, src, dst
      
    )
  )
)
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
