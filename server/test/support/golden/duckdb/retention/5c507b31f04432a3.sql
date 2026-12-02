WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 30) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('week', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill,
     least(toTimeZone(_ket_shift(toTimeZone(to_ts, {tz:String}), {tz:String}, +(8), 'WEEK'), 'UTC'), now_ts + toIntervalMillisecond(1)) AS ret_to
SELECT bd, toUnixTimestamp(c) AS ts, formatDateTime(c, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS cohort,
       CAST(date_diff('day', DATE '1970-01-01', CAST(date_trunc('week', timezone({tz:String}, CAST(now_ts AS TIMESTAMP) AT TIME ZONE 'UTC')) AS DATE)) // 7 AS BIGINT) - CAST(date_diff('day', DATE '1970-01-01', CAST(date_trunc('week', timezone({tz:String}, CAST(c AS TIMESTAMP) AT TIME ZONE 'UTC')) AS DATE)) // 7 AS BIGINT) + 1 AS started, cnt
FROM (
WITH _fill AS (
  SELECT bd, c, sumForEach(hits) AS cnt FROM (
    SELECT bd, st.2 AS c, arrayMap(k -> toUInt64(k = 0 OR bitmapContains(rets, toUInt32(st.1 + k))), range(8)) AS hits
    FROM (
      SELECT ket_canon(user_id) AS u,
      minIf(ts, (event = {p0:String} AND (toString(properties.`plan`) = {p1:String}))) AS first,
      '' AS bd,
      if(first >= from_ts AND first < to_ts, [(CAST(date_diff('day', DATE '1970-01-01', CAST(date_trunc('week', timezone({tz:String}, CAST(first AS TIMESTAMP) AT TIME ZONE 'UTC')) AS DATE)) // 7 AS BIGINT), CAST(timezone({tz:String}, date_trunc('week', timezone({tz:String}, CAST(first AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP))], []) AS starts,
      groupBitmapStateIf(toUInt32(CAST(date_diff('day', DATE '1970-01-01', CAST(date_trunc('week', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC')) AS DATE)) // 7 AS BIGINT)), (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       arg_max(if(value_type IN ('string', 'datetime'), json_extract_string(value, '$'), value), version) AS sx,
       arg_max(is_deleted, version) AS del, arg_max(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) WHERE sx = {p4:String}))) AS rets
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (has({p5:Array(String)}, toString(properties.`plan`)))
        AND ts >= from_ts AND ts < ret_to AND ((event = {p0:String} AND (toString(properties.`plan`) = {p1:String})) OR (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       arg_max(if(value_type IN ('string', 'datetime'), json_extract_string(value, '$'), value), version) AS sx,
       arg_max(is_deleted, version) AS del, arg_max(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) WHERE sx = {p4:String})))
      GROUP BY u
    ) CROSS JOIN unnest(starts) AS _aj_st(st)
  )
  GROUP BY bd, c
)
SELECT * FROM _fill
UNION ALL BY NAME
SELECT k.*, g.c, [] AS cnt FROM (SELECT DISTINCT bd FROM _fill UNION ALL SELECT '' AS bd WHERE NOT EXISTS (SELECT 1 FROM _fill)) k CROSS JOIN (SELECT _ket_utc(x, {tz:String}) AS c FROM (SELECT unnest(range(_ket_local(from_fill, {tz:String}), _ket_local(to_fill, {tz:String}), INTERVAL 1 WEEK)) AS x)) g
WHERE NOT EXISTS (SELECT 1 FROM _fill f WHERE f.c = g.c AND f.bd IS NOT DISTINCT FROM k.bd)
ORDER BY bd, c
)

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
