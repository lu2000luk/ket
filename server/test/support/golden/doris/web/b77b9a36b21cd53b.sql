-- no Doris equivalent: ket_canon
SELECT cast(unix_timestamp(b) AS BIGINT) AS ts, concat(date_format(convert_tz(b, 'UTC', {tz:String}), '%Y-%m-%dT%H:%i:%S'), concat(if(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String})) < 0, '-', '+'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) DIV 60 AS STRING), 2, '0'), lpad(cast(abs(timestampdiff(MINUTE, b, convert_tz(b, 'UTC', {tz:String}))) % 60 AS STRING), 2, '0'))) AS bucket,
       if(v IN (SELECT v FROM (SELECT cast(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME) AS b, ket_canon(user_id) AS u, max_by(app_version, ts) AS v
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND app_version != '' AND is_bot = 0 GROUP BY b, u
) AS _ket_d1 GROUP BY v ORDER BY count(*) DESC, v LIMIT 3), v, '$other')
         AS version,
       count(*) AS users
FROM (SELECT cast(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME) AS b, ket_canon(user_id) AS u, max_by(app_version, ts) AS v
FROM ket.events WHERE env_id = {env:UUID} AND ts >= (cast(convert_tz(date_trunc(convert_tz(convert_tz(days_sub(convert_tz((from_millisecond({now:Int64})), 'UTC', {tz:String}), 14), {tz:String}, 'UTC'), 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3))) AND ts < (least((from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND, (from_millisecond({now:Int64})) + INTERVAL 1 MILLISECOND)) AND app_version != '' AND is_bot = 0 GROUP BY b, u
) AS _ket_d2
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
