WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts,
     toTimeZone(toDateTime64(toDate({p0:String}), 3, {tz:String}), 'UTC') AS from_ts,
     least(toTimeZone(addDays(toDateTime64(toDate({p1:String}), 3, {tz:String}), 1), 'UTC'), now_ts + toIntervalMillisecond(1)) AS to_ts,
     CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(from_ts AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS from_fill,
     toDateTime(to_ts + toIntervalMillisecond(999), {tz:String}) AS to_fill
SELECT event, count() AS n
FROM ket.events
WHERE env_id = {env:UUID} AND ts >= from_ts AND ts < to_ts AND properties.`revenue` IS NOT NULL
GROUP BY event
ORDER BY n DESC, event
LIMIT 5

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1777766400000
-- p0 = "2026-05-01"
-- p1 = "2026-05-02"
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
-- setting log_comment = "{\"op\":\"ad_spend.report\",\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
