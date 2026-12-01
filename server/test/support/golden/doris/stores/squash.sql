SELECT DISTINCT year(e.ts) * 100 + month(e.ts) FROM ket.events AS e
INNER JOIN (SELECT env_id, from_user_id, to_user_id FROM ket.user_id_overrides WHERE squashed = 0 AND is_deleted = 0 AND created_at < from_millisecond(1789996400000)) AS o ON e.env_id = o.env_id AND e.user_id = o.from_user_id
WHERE 1 = 1 
;

SELECT DISTINCT year(e.ts) * 100 + month(e.ts) FROM ket.events AS e
INNER JOIN (SELECT env_id, from_user_id, to_user_id FROM ket.user_id_overrides WHERE is_deleted = 0) AS o ON e.env_id = o.env_id AND e.user_id = o.from_user_id
WHERE 1 = 1 AND e.ts >= from_millisecond(<month>)
;

UPDATE ket.events SET user_id = o.to_user_id FROM (SELECT env_id, from_user_id, to_user_id FROM ket.user_id_overrides WHERE is_deleted = 0) AS o WHERE ts >= from_millisecond(1785542400000) AND ts < from_millisecond(1788220800000) AND o.env_id = events.env_id AND o.from_user_id = events.user_id;

SELECT cast(env_id AS STRING), cast(from_user_id AS STRING), from_distinct_id FROM ket.user_id_overrides
WHERE is_deleted = 1 AND created_at >= from_millisecond(1789996400000)
;

UPDATE ket.events SET user_id = 'e57ba07e-68a0-89f9-8133-c7bcaef92353' WHERE env_id = '00000000-0000-0000-0000-000000000001' AND distinct_id = 'a_1' AND app_user_id = '' AND user_id != 'e57ba07e-68a0-89f9-8133-c7bcaef92353';

INSERT INTO ket.user_properties (`env_id`, `user_id`, `key`, `value`, `value_type`, `version`, `is_deleted`, `ts`, `source_uuid`) SELECT p.env_id, o.to_user_id, p.key, p.value, p.value_type, p.version, p.is_deleted, p.ts, p.source_uuid
FROM ket.user_properties AS p
INNER JOIN (SELECT env_id, from_user_id, to_user_id FROM ket.user_id_overrides WHERE squashed = 0 AND is_deleted = 0 AND created_at < from_millisecond(1789996400000)) AS o
  ON p.env_id = o.env_id AND p.user_id = o.from_user_id
;

DELETE FROM ket.user_properties WHERE EXISTS (SELECT 1 FROM (SELECT env_id, from_user_id FROM ket.user_id_overrides WHERE squashed = 0 AND is_deleted = 0 AND created_at < from_millisecond(1789996400000)) AS o WHERE o.env_id = user_properties.env_id AND o.from_user_id = user_properties.user_id);

SELECT count(*) FROM (SELECT 1 FROM ket.user_id_overrides WHERE squashed = 0 AND is_deleted = 0 AND created_at < from_millisecond(1789996400000)) AS x;

UPDATE ket.user_id_overrides SET squashed = 1, version = version + 1 WHERE squashed = 0 AND is_deleted = 0 AND created_at < from_millisecond(1789996400000);

INSERT INTO ket.user_overrides_map (`env_id`, `from_user_id`, `to_user_id`, `version`)
SELECT o.env_id, o.from_user_id, if(o.is_deleted = 1, o.from_user_id, o.to_user_id), o.version
FROM ket.user_id_overrides AS o LEFT JOIN ket.user_overrides_map AS m
  ON m.env_id = o.env_id AND m.from_user_id = o.from_user_id
WHERE m.from_user_id IS NULL OR m.version < o.version
;
