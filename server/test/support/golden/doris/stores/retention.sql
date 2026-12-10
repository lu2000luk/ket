SELECT DISTINCT `env_id`, `user_id`, `device_id` FROM user_devices WHERE retention_days > 0 AND days_add(last_seen, retention_days) < from_second(1790000000) LIMIT 10000;

DELETE FROM user_devices WHERE `env_id` = 'v_env_id' AND `user_id` = 'v_user_id' AND `device_id` IN ('v_device_id');

SELECT DISTINCT `env_id`, `user_id`, `os`, `lib` FROM user_platforms WHERE retention_days > 0 AND days_add(last_seen, retention_days) < from_second(1790000000) LIMIT 10000;

DELETE FROM user_platforms WHERE `env_id` = 'v_env_id' AND `user_id` = 'v_user_id' AND `os` = 'v_os' AND `lib` IN ('v_lib');

SELECT DISTINCT `env_id`, `user_id` FROM users WHERE retention_days > 0 AND days_add(last_seen, retention_days) < from_second(1790000000) LIMIT 10000;

DELETE FROM users WHERE `env_id` = 'v_env_id' AND `user_id` IN ('v_user_id');

SELECT milliseconds_diff(ts, '1970-01-01 00:00:00'), key FROM object_refs
WHERE env_id = '00000000-0000-0000-0000-000000000001' AND array_contains(['attachments'], kind)
  AND ts < from_second(1790000000)
  AND (ts > from_millisecond(0) OR (ts = from_millisecond(0) AND key > ''))
ORDER BY ts, key
LIMIT 1000
;

DELETE FROM events WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `user_id`, `event`, `day` FROM user_event_counts WHERE cast(least(cast(day AS DATE) + INTERVAL (retention_days) DAY, cast('2149-06-06' AS DATE)) AS DATE) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM user_event_counts WHERE `env_id` = 'v_env_id' AND `user_id` = 'v_user_id' AND `event` = 'v_event' AND `day` IN ('v_day');

SELECT DISTINCT `env_id`, `session_id` FROM sessions WHERE cast(least(end_ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM sessions WHERE `env_id` = 'v_env_id' AND `session_id` IN ('v_session_id');

DELETE FROM crash_occurrences WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM feedback WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM ai_requests WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `flag_key`, `day`, `user_id`, `variant` FROM flag_exposures WHERE cast(least(cast(day AS DATE) + INTERVAL (retention_days) DAY, cast('2149-06-06' AS DATE)) AS DATE) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM flag_exposures WHERE `env_id` = 'v_env_id' AND `flag_key` = 'v_flag_key' AND `day` = 'v_day' AND `user_id` = 'v_user_id' AND `variant` IN ('v_variant');

SELECT DISTINCT `env_id`, `retention_days`, `ts` FROM heatmap_points WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM heatmap_points WHERE `env_id` = 'v_env_id' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

DELETE FROM ai_bodies WHERE cast(least(ts + INTERVAL (body_retention_days + if(request_ref != '' OR response_ref != '', 3, 0)) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM ai_satisfaction_estimates WHERE cast(least(msg_ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM release_sessions WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `release`, `client_id`, `day` FROM release_health_daily WHERE cast(least(cast(day AS DATE) + INTERVAL (retention_days) DAY, cast('2149-06-06' AS DATE)) AS DATE) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM release_health_daily WHERE `env_id` = 'v_env_id' AND `release` = 'v_release' AND `client_id` = 'v_client_id' AND `day` IN ('v_day');

DELETE FROM consent_records WHERE cast(least(received_at + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `kind`, `retention_days`, `ts` FROM object_refs WHERE cast(least(ts + INTERVAL (retention_days + 7) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM object_refs WHERE `env_id` = 'v_env_id' AND `kind` = 'v_kind' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

SELECT DISTINCT `env_id`, `retention_days`, `ts` FROM deliveries WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM deliveries WHERE `env_id` = 'v_env_id' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

DELETE FROM user_behavior_vectors WHERE window_end + INTERVAL 90 DAY <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `ts`, `flag_key`, `variant`, `source` FROM flag_eval_counts WHERE cast(ts AS DATETIME(3)) + INTERVAL 400 DAY <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM flag_eval_counts WHERE `env_id` = 'v_env_id' AND `ts` = 'v_ts' AND `flag_key` = 'v_flag_key' AND `variant` = 'v_variant' AND `source` IN ('v_source');

SELECT DISTINCT `env_id`, `partition`, `expires_at` FROM ai_semantic_cache WHERE cast(expires_at AS DATETIME(3)) + INTERVAL 1 HOUR <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM ai_semantic_cache WHERE `env_id` = 'v_env_id' AND `partition` = 'v_partition' AND `expires_at` IN ('v_expires_at');

DELETE FROM feedback_texts WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

SELECT DISTINCT `env_id`, `service_name`, `retention_days`, `ts` FROM otel_spans WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM otel_spans WHERE `env_id` = 'v_env_id' AND `service_name` = 'v_service_name' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

SELECT DISTINCT `env_id`, `day`, `trace_id`, `user_id` FROM otel_traces WHERE cast(least(cast(day AS DATE) + INTERVAL (retention_days) DAY, cast('2149-06-06' AS DATE)) AS DATE) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM otel_traces WHERE `env_id` = 'v_env_id' AND `day` = 'v_day' AND `trace_id` = 'v_trace_id' AND `user_id` IN ('v_user_id');

SELECT DISTINCT `env_id`, `service_name`, `retention_days`, `ts` FROM otel_logs WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM otel_logs WHERE `env_id` = 'v_env_id' AND `service_name` = 'v_service_name' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

SELECT DISTINCT `env_id`, `name`, `series_hash`, `retention_days`, `ts` FROM otel_metrics WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM otel_metrics WHERE `env_id` = 'v_env_id' AND `name` = 'v_name' AND `series_hash` = 'v_series_hash' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

SELECT DISTINCT `env_id`, `retention_days`, `ts` FROM request_traces WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3)) LIMIT 10000;

DELETE FROM request_traces WHERE `env_id` = 'v_env_id' AND `retention_days` = 'v_retention_days' AND `ts` IN ('v_ts');

DELETE FROM broadcast_recipients WHERE cast(least(planned_at + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM krm_samples WHERE cast(least(ts + INTERVAL (retention_h) HOUR, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM krm_rollups WHERE cast(least(ts + INTERVAL (retention_h) HOUR, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM krm_series WHERE cast(least(last_seen + INTERVAL (retention_h) HOUR, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));

DELETE FROM edge_http_logs WHERE cast(least(ts + INTERVAL (retention_days) DAY, cast('2106-02-07 06:28:15' AS DATETIME(3))) AS DATETIME(3)) <= cast('2026-09-21 14:13:20' AS DATETIME(3));
