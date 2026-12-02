WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts, now_ts - toIntervalMinute(15) AS from_ts
SELECT count(DISTINCT ket_canon(user_id)), count(DISTINCT session_id) FILTER (WHERE session_id != toUUID('00000000-0000-0000-0000-000000000000')), countIf(event = '$pageview')
FROM ket.events WHERE env_id = {env:UUID} AND ts > from_ts AND ts <= now_ts AND is_bot = 0

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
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
-- setting log_comment = "{\"op\":\"insights.web_live\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"

-- next statement
WITH fromUnixTimestamp64Milli({now:Int64}, 'UTC') AS now_ts, now_ts - toIntervalMinute(15) AS from_ts
SELECT d.1 AS dim, d.2 AS value, count(DISTINCT ket_canon(user_id)) AS vis, count() AS pvs
FROM ket.events
CROSS JOIN unnest([('pages', pathname), ('referrers', toString(referring_domain)),
            ('countries', toString(country_code))]) AS _aj_d(d)
WHERE env_id = {env:UUID} AND ts > from_ts AND ts <= now_ts AND is_bot = 0 AND event = '$pageview'
GROUP BY dim, value ORDER BY dim, vis DESC, pvs DESC, value LIMIT 5 BY dim

-- env = "00000000-0000-0000-0000-0000000000e1"
-- now = 1775822400000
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
-- setting log_comment = "{\"op\":\"insights.web_live\",\"request_id\":null,\"env_id\":\"00000000-0000-0000-0000-0000000000e1\"}"
