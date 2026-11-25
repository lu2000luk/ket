WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(toStartOfDay(subtractDays(toTimeZone(now_ts, {tz:String}), 30), {tz:String}), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     toDateTime(toStartOfWeek(from_ts, 1, {tz:String}), {tz:String}) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill,
     least(toTimeZone(toTimeZone(to_ts, {tz:String}) + INTERVAL 8 WEEK, 'UTC'), now_ts + toIntervalMillisecond(1)) AS ret_to
SELECT bd, toUnixTimestamp(c) AS ts, formatDateTime(c, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS cohort,
       toInt64(intDiv(toRelativeDayNum(toStartOfWeek(now_ts, 1, {tz:String})), 7)) - toInt64(intDiv(toRelativeDayNum(toStartOfWeek(c, 1, {tz:String})), 7)) + 1 AS started, cnt
FROM (
  SELECT bd, c, sumForEach(hits) AS cnt FROM (
    SELECT bd, st.2 AS c, arrayMap(k -> toUInt64(k = 0 OR bitmapContains(rets, toUInt32(st.1 + k))), range(8)) AS hits
    FROM (
      SELECT ket_canon(user_id) AS u,
      minIf(ts, (event = {p0:String} AND (toString(properties.`plan`) = {p1:String}))) AS first,
      '' AS bd,
      if(first >= from_ts AND first < to_ts, [(toInt64(intDiv(toRelativeDayNum(toStartOfWeek(first, 1, {tz:String})), 7)), toDateTime(toStartOfWeek(first, 1, {tz:String}), {tz:String}))], []) AS starts,
      groupBitmapStateIf(toUInt32(toInt64(intDiv(toRelativeDayNum(toStartOfWeek(ts, 1, {tz:String})), 7))), (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       argMax(if(value_type IN ('string', 'datetime'), JSONExtractString(value), value), version) AS sx,
       argMax(is_deleted, version) AS del, argMax(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) WHERE sx = {p4:String}))) AS rets
      FROM ket.events
      WHERE env_id = {env:UUID}
        AND is_bot = 0
        AND (has({p5:Array(String)}, toString(properties.`plan`)))
        AND ts >= from_ts AND ts < ret_to AND ((event = {p0:String} AND (toString(properties.`plan`) = {p1:String})) OR (event = {p2:String} AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       argMax(if(value_type IN ('string', 'datetime'), JSONExtractString(value), value), version) AS sx,
       argMax(is_deleted, version) AS del, argMax(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p3:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) WHERE sx = {p4:String})))
      GROUP BY u
    ) ARRAY JOIN starts AS st
  )
  GROUP BY bd, c
  ORDER BY bd, c WITH FILL FROM from_fill TO to_fill STEP INTERVAL 1 WEEK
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
