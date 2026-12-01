-- no Doris equivalent: ket_canon
SELECT approx_count_distinct(ket_canon(user_id)), approx_count_distinct(if(session_id != '00000000-0000-0000-0000-000000000000', session_id, NULL)), coalesce(sum(CASE WHEN event = '$pageview' THEN 1 ELSE 0 END), 0)
FROM ket.events WHERE env_id = {env:UUID} AND ts > ((from_millisecond({now:Int64})) - INTERVAL 15 MINUTE) AND ts <= (from_millisecond({now:Int64})) AND is_bot = 0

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
-- no Doris equivalent: ket_canon
SELECT dim, value, vis, pvs FROM (SELECT *, row_number() OVER (PARTITION BY dim ORDER BY dim, vis DESC, pvs DESC, value) AS _ket_rn FROM (SELECT struct_element(d, 1) AS dim, struct_element(d, 2) AS value, approx_count_distinct(ket_canon(user_id)) AS vis, count(*) AS pvs
FROM ket.events
LATERAL VIEW explode([struct('pages', pathname), struct('referrers', cast(referring_domain AS STRING)),
            struct('countries', cast(country_code AS STRING))]) t_d AS d
WHERE env_id = {env:UUID} AND ts > ((from_millisecond({now:Int64})) - INTERVAL 15 MINUTE) AND ts <= (from_millisecond({now:Int64})) AND is_bot = 0 AND event = '$pageview'
GROUP BY dim, value) AS _ket_lb1) AS _ket_lb2 WHERE _ket_rn <= 5 ORDER BY dim, vis DESC, pvs DESC, value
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
