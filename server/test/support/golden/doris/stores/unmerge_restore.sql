SELECT cast(env_id AS STRING), cast(from_user_id AS STRING), from_distinct_id FROM ket.user_id_overrides
WHERE is_deleted = 1 AND created_at >= from_millisecond(0)
;

UPDATE ket.events SET user_id = 'e57ba07e-68a0-89f9-8133-c7bcaef92353' WHERE env_id = '00000000-0000-0000-0000-000000000001' AND distinct_id = 'a_1' AND app_user_id = '' AND user_id != 'e57ba07e-68a0-89f9-8133-c7bcaef92353';
