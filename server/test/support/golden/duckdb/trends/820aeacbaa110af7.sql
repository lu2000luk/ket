WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 30) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT s, bd, toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket, v
FROM (
WITH _fill AS (
  SELECT s, bd, b, v FROM (
  SELECT toUInt8(0) AS s, '' AS bd, CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS b, toNullable(toFloat64(count())) AS v
  FROM ket.events
  WHERE env_id = {env:UUID}
    AND event = {p0:String}
    AND ts >= from_ts
    AND ts < to_ts
    AND is_bot = 0
    AND (toString(properties.`plan`) = {p1:String})
    AND (has({p2:Array(String)}, toString(properties.`plan`)))
    AND (positionCaseInsensitiveUTF8(toString(properties.`plan`), {p3:String}) > 0)
    AND (match(toString(properties.`plan`), {p4:String}))
    AND ket_canon(user_id) IN (SELECT u FROM (SELECT ket_canon(user_id) AS u,
       arg_max(if(value_type IN ('string', 'datetime'), json_extract_string(value, '$'), value), version) AS sx,
       arg_max(is_deleted, version) AS del, arg_max(value_type, version) AS vt
FROM ket.user_properties
WHERE env_id = {env:UUID} AND key = {p5:String}
GROUP BY u HAVING del = 0 AND vt != 'null'
) WHERE sx = {p6:String})
  GROUP BY bd, b

  )
)
SELECT * FROM _fill
UNION ALL BY NAME
SELECT k.*, g.b, NULL AS v FROM (SELECT DISTINCT s, bd FROM _fill UNION ALL SELECT toUInt8(0) AS s, '' AS bd WHERE NOT EXISTS (SELECT 1 FROM _fill)) k CROSS JOIN (SELECT _ket_utc(x, {tz:String}) AS b FROM (SELECT unnest(range(_ket_local(from_fill, {tz:String}), _ket_local(to_fill, {tz:String}), INTERVAL 1 DAY)) AS x)) g
WHERE NOT EXISTS (SELECT 1 FROM _fill f WHERE f.b = g.b AND f.s IS NOT DISTINCT FROM k.s AND f.bd IS NOT DISTINCT FROM k.bd)
ORDER BY s, bd, b
)

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
-- p0 = "x'); DROP TABLE events; --"
-- p1 = "x'); DROP TABLE events; --"
-- p2 = ["x'); DROP TABLE events; --", "b"]
-- p3 = "x'); DROP TABLE events; --"
-- p4 = "x'); DROP TABLE events; --"
-- p5 = "x'); DROP TABLE events; --"
-- p6 = "x'); DROP TABLE events; --"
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
