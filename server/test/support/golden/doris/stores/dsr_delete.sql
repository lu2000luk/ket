SELECT count(*) FROM ai_bodies WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM ai_bodies WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM ai_requests WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id));

DELETE FROM ai_requests WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id));

SELECT count(*) FROM ai_satisfaction_estimates WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM ai_satisfaction_estimates WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM ai_semantic_cache WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['u_1'], app_user_id));

DELETE FROM ai_semantic_cache WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `app_user_id` IN ('u_1');

SELECT count(*) FROM ai_spend_15m WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM ai_spend_15m WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM ai_spend_daily WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM ai_spend_daily WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM audience_list_members WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM audience_list_members WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM broadcast_recipients WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM broadcast_recipients WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM cohort_members WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM cohort_members WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM consent_records WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id) OR array_contains(['a_1'], anonymous_id) OR array_contains(['u_1'], app_user_id));

DELETE FROM consent_records WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id) OR array_contains(['a_1'], anonymous_id) OR array_contains(['u_1'], app_user_id));

SELECT count(*) FROM crash_occurrences WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

DELETE FROM crash_occurrences WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT count(*) FROM deliveries WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM deliveries WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM edge_http_logs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM edge_http_logs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM events WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id) OR array_contains(['u_1', 'a_1'], distinct_id));

DELETE FROM events WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT count(*) FROM feedback WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

DELETE FROM feedback WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT count(*) FROM feedback_texts WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id));

DELETE FROM feedback_texts WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id));

SELECT count(*) FROM flag_exposures WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT DISTINCT `env_id`, `flag_key`, `day`, `user_id`, `variant` FROM flag_exposures WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id)) LIMIT 10000;

DELETE FROM flag_exposures WHERE `env_id` = 'v_env_id' AND `flag_key` = 'v_flag_key' AND `day` = 'v_day' AND `user_id` = 'v_user_id' AND `variant` IN ('v_variant');

SELECT count(*) FROM heatmap_points WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM heatmap_points WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM object_refs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id));

SELECT DISTINCT `env_id`, `kind`, `user_id`, `app_user_id`, `anonymous_id`, `ts` FROM object_refs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1'], app_user_id) OR array_contains(['a_1'], anonymous_id)) LIMIT 10000;

DELETE FROM object_refs WHERE `env_id` = 'v_env_id' AND `kind` = 'v_kind' AND `user_id` = 'v_user_id' AND `app_user_id` = 'v_app_user_id' AND `anonymous_id` = 'v_anonymous_id' AND `ts` IN ('v_ts');

SELECT count(*) FROM otel_logs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT DISTINCT `env_id`, `service_name`, `user_id`, `distinct_id`, `ts` FROM otel_logs WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id)) LIMIT 10000;

DELETE FROM otel_logs WHERE `env_id` = 'v_env_id' AND `service_name` = 'v_service_name' AND `user_id` = 'v_user_id' AND `distinct_id` = 'v_distinct_id' AND `ts` IN ('v_ts');

SELECT count(*) FROM otel_spans WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT DISTINCT `env_id`, `service_name`, `user_id`, `distinct_id`, `ts` FROM otel_spans WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id)) LIMIT 10000;

DELETE FROM otel_spans WHERE `env_id` = 'v_env_id' AND `service_name` = 'v_service_name' AND `user_id` = 'v_user_id' AND `distinct_id` = 'v_distinct_id' AND `ts` IN ('v_ts');

SELECT count(*) FROM otel_traces WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM otel_traces WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM policy_assignments WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM policy_assignments WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM release_sessions WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM release_sessions WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM request_traces WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT DISTINCT `env_id`, `user_id`, `distinct_id`, `ts` FROM request_traces WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id)) LIMIT 10000;

DELETE FROM request_traces WHERE `env_id` = 'v_env_id' AND `user_id` = 'v_user_id' AND `distinct_id` = 'v_distinct_id' AND `ts` IN ('v_ts');

SELECT count(*) FROM revenue_events WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

DELETE FROM revenue_events WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id) OR array_contains(['u_1', 'a_1'], distinct_id));

SELECT count(*) FROM script_invocations WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM script_invocations WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM sessions WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT DISTINCT `env_id`, `session_id` FROM sessions WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id)) LIMIT 10000;

DELETE FROM sessions WHERE `env_id` = 'v_env_id' AND `session_id` IN ('v_session_id');

SELECT count(*) FROM user_behavior_vectors WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_behavior_vectors WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM user_devices WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_devices WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM user_event_counts WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_event_counts WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM user_id_overrides WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], from_user_id) OR array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], to_user_id) OR array_contains(['u_1', 'a_1'], from_distinct_id));

DELETE FROM user_id_overrides WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], from_user_id) OR array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], to_user_id) OR array_contains(['u_1', 'a_1'], from_distinct_id));

DELETE FROM user_overrides_map WHERE NOT EXISTS (SELECT 1 FROM user_id_overrides AS o
  WHERE o.env_id = user_overrides_map.env_id AND o.from_user_id = user_overrides_map.from_user_id)
;

SELECT count(*) FROM user_kv_changes WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_kv_changes WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM user_platforms WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_platforms WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');

SELECT count(*) FROM user_properties WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM user_properties WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

SELECT count(*) FROM users WHERE env_id = '00000000-0000-0000-0000-000000000001' AND (array_contains(['e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353'], user_id));

DELETE FROM users WHERE `env_id` = '00000000-0000-0000-0000-000000000001' AND `user_id` IN ('e423a905-040e-829a-b814-279eee8d71c9', 'e57ba07e-68a0-89f9-8133-c7bcaef92353');
