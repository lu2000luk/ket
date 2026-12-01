WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 30) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill,
     _ket_shift(from_fill, {tz:String}, -(1), 'DAY') AS read_from,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(now_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS run_b
SELECT bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
       c_new, c_ret, c_res, c_dor, toUInt8(b = run_b) AS running
FROM (
WITH _fill AS (
  SELECT bd, toTimeZone(st.1, {tz:String}) AS b, countIf(st.2 = 1) AS c_new, countIf(st.2 = 2) AS c_ret,
         countIf(st.2 = 3) AS c_res, countIf(st.2 = 4) AS c_dor
  FROM (
    SELECT bd, arrayConcat(
             arrayMap(x -> (x, if(x = fb, 1, if(has(bs, CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(_ket_shift(toTimeZone(x, {tz:String}), {tz:String}, -(1), 'DAY') AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP)), 2, 3))),
                      arrayFilter(x -> x >= from_fill, bs)),
             arrayMap(x -> (CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(_ket_shift(toTimeZone(x, {tz:String}), {tz:String}, +(1), 'DAY') AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 4),
                      arrayFilter(x -> CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(_ket_shift(toTimeZone(x, {tz:String}), {tz:String}, +(1), 'DAY') AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) >= from_fill AND CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(_ket_shift(toTimeZone(x, {tz:String}), {tz:String}, +(1), 'DAY') AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) < to_ts AND NOT has(bs, CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(_ket_shift(toTimeZone(x, {tz:String}), {tz:String}, +(1), 'DAY') AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP)), bs))
           ) AS sts
    FROM (
      SELECT u, groupUniqArrayArray(ab) AS bs, CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(min(first) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS fb,
             anyIf(bd0, bd0 != '') AS bd
      FROM (
        SELECT ket_canon(user_id) AS u, groupUniqArray(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP)) AS ab,
               min(ts) AS first, any('') AS bd0
        FROM ket.events
        WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (toString(properties.`plan`) = {p0:String})
              AND ts >= read_from AND ts < to_ts AND (event = {p1:String} AND (toString(properties.`plan`) = {p2:String}))
        GROUP BY u
        UNION ALL
        -- the typed empty array keeps both branches' columns the same type
        SELECT ket_canon(user_id) AS u, groupUniqArrayIf(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(first_seen AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 0) AS ab,
               min(first_seen) AS first, '' AS bd0
        FROM ket.users
        WHERE env_id = {env:UUID} AND first_seen < to_ts
        GROUP BY u
      )
      GROUP BY u
      HAVING notEmpty(bs)
    )
  )
  CROSS JOIN unnest(sts) AS _aj_st(st)
  GROUP BY bd, b
)
SELECT * FROM _fill
UNION ALL BY NAME
SELECT k.*, g.b, toUInt64(0) AS c_new, toUInt64(0) AS c_ret, toUInt64(0) AS c_res, toUInt64(0) AS c_dor FROM (SELECT DISTINCT bd FROM _fill UNION ALL SELECT '' AS bd WHERE NOT EXISTS (SELECT 1 FROM _fill)) k CROSS JOIN (SELECT _ket_utc(x, {tz:String}) AS b FROM (SELECT unnest(range(_ket_local(from_fill, {tz:String}), _ket_local(to_fill, {tz:String}), INTERVAL 1 DAY)) AS x)) g
WHERE NOT EXISTS (SELECT 1 FROM _fill f WHERE f.b = g.b AND f.bd IS NOT DISTINCT FROM k.bd)
ORDER BY bd, b
)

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
