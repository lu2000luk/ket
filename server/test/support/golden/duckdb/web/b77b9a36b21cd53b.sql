WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toDateTime64(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(subtractDays(toTimeZone(now_ts, {tz:String}), 14) AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), 3, 'UTC') AS from_ts,
     least(now_ts + toIntervalMillisecond(1), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT toUnixTimestamp(b) AS ts, formatDateTime(b, '%Y-%m-%dT%H:%i:%S%z', {tz:String}) AS bucket,
       if(v IN (SELECT v FROM (SELECT toDateTime(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), {tz:String}) AS b, ket_canon(user_id) AS u, arg_max(app_version, ts) AS v
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND app_version != '' AND is_bot = 0 GROUP BY b, u
) GROUP BY v ORDER BY count() DESC, v LIMIT 3), v, '$other')
         AS version,
       count() AS users
FROM (SELECT toDateTime(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP), {tz:String}) AS b, ket_canon(user_id) AS u, arg_max(app_version, ts) AS v
FROM ket.events WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND app_version != '' AND is_bot = 0 GROUP BY b, u
)
GROUP BY b, version ORDER BY b, users DESC, version

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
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
-- setting log_comment = "{\"op\":\"insights.release_adoption\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
