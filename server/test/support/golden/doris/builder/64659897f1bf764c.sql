-- text eq
SELECT count(*) AS count
FROM events
WHERE events.event = 'purchase'



-- next statement
-- text neq
SELECT count(*) AS count
FROM events
WHERE events.event != 'purchase'



-- next statement
-- text contains
SELECT count(*) AS count
FROM events
WHERE locate(lower('URCH'), lower(events.event)) > 0



-- next statement
-- text not_contains
SELECT count(*) AS count
FROM events
WHERE locate(lower('urch'), lower(events.event)) = 0



-- next statement
-- text starts_with
SELECT count(*) AS count
FROM events
WHERE starts_with(events.event, 'sign')



-- next statement
-- text ends_with
SELECT count(*) AS count
FROM events
WHERE ends_with(events.event, 'view')



-- next statement
-- text regex
SELECT count(*) AS count
FROM events
WHERE regexp(events.event, '^p.*e$')



-- next statement
-- text in
SELECT count(*) AS count
FROM events
WHERE events.event IN ('view', 'signup')



-- next statement
-- text nin
SELECT count(*) AS count
FROM events
WHERE events.event NOT IN ('view')



-- next statement
-- property is_set
SELECT count(*) AS count
FROM events
WHERE `events`.`properties`.`plan` IS NOT NULL



-- next statement
-- property is_not_set
SELECT count(*) AS count
FROM events
WHERE `events`.`properties`.`plan` IS NULL



-- next statement
-- property text eq
SELECT count(*) AS count
FROM events
WHERE cast(`events`.`properties`.`plan` AS STRING) = 'pro'



-- next statement
-- property text in
SELECT count(*) AS count
FROM events
WHERE cast(`events`.`properties`.`plan` AS STRING) IN ('pro', 'free')



-- next statement
-- property contains
SELECT count(*) AS count
FROM events
WHERE locate(lower('RO'), lower(cast(`events`.`properties`.`plan` AS STRING))) > 0



-- next statement
-- number gt
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) > 500



-- next statement
-- number gte
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) >= 300



-- next statement
-- number lt
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) < 1000



-- next statement
-- number lte
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) <= 300



-- next statement
-- number eq
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) = 300



-- next statement
-- number neq
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) != 300



-- next statement
-- number between
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) BETWEEN 100 AND 2000



-- next statement
-- number in
SELECT count(*) AS count
FROM events
WHERE cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) IN (300, 1250)



-- next statement
-- time in_last
SELECT count(*) AS count
FROM events
WHERE events.timestamp >= (now(3) - INTERVAL 3650 DAY)



-- next statement
-- time in_last, nothing
SELECT count(*) AS count
FROM events
WHERE events.timestamp >= (now(3) - INTERVAL 1 MINUTE)



-- next statement
-- time between
SELECT count(*) AS count
FROM events
WHERE events.timestamp BETWEEN '2026-03-01' AND '2026-03-01 23:59:59'



-- next statement
-- time before
SELECT count(*) AS count
FROM events
WHERE events.timestamp < '2026-03-02'



-- next statement
-- time after
SELECT count(*) AS count
FROM events
WHERE events.timestamp > '2026-03-02 05:00:00'



-- next statement
-- time on
SELECT count(*) AS count
FROM events
WHERE to_date(events.timestamp) = '2026-03-02'



-- next statement
-- time on, in a zone
SELECT count(*) AS count
FROM events
WHERE to_date(convert_tz(events.timestamp, 'UTC', 'America/New_York')) = '2026-03-02'



-- next statement
-- time this day
SELECT count(*) AS count
FROM events
WHERE date_trunc(events.timestamp, 'day') = date_trunc(now(3), 'day')



-- next statement
-- time this week, in a zone
SELECT count(*) AS count
FROM events
WHERE convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'Europe/Rome'), 'week'), 'Europe/Rome', 'UTC') = convert_tz(date_trunc(convert_tz(now(3), 'UTC', 'Europe/Rome'), 'week'), 'Europe/Rome', 'UTC')



-- next statement
-- time in_range
SELECT count(*) AS count
FROM events
WHERE events.timestamp BETWEEN from_millisecond({p0:Int64}) AND from_millisecond({p1:Int64})
-- p0 = 1772323200000
-- p1 = 1772409600000


-- next statement
-- boolean column is_false
SELECT count(*) AS count
FROM events
WHERE cast(events.is_bot AS TINYINT) = 0



-- next statement
-- boolean column is_true
SELECT count(*) AS count
FROM events
WHERE cast(events.is_bot AS TINYINT) = 1



-- next statement
-- boolean property is_true
SELECT count(*) AS count
FROM events
WHERE cast(`events`.`properties`.`vip` AS STRING) = 'true'



-- next statement
-- id eq
SELECT count(*) AS count
FROM events
WHERE events.user_id = {p0:UUID}
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- id in
SELECT count(*) AS count
FROM events
WHERE events.user_id IN ({p0:UUID}, {p1:UUID})
-- p0 = "00000000-0000-0000-0000-000000000001"
-- p1 = "00000000-0000-0000-0000-000000000002"


-- next statement
-- cohort
SELECT count(*) AS count
FROM events
WHERE (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- not in cohort
SELECT count(*) AS count
FROM events
WHERE NOT (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- user property
SELECT count(*) AS count
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(any_value(if(`key` = {p0:String}, `value`, NULL)), 'Dynamic') AS `country` FROM `db`.`user_properties_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__up` ON `__up`.`user_id` = `events`.`user_id`
WHERE cast(`__up`.`country` AS STRING) = 'IT'
-- p0 = "country"


-- next statement
-- user kv
SELECT count(*) AS count
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(any_value(if(`key` = {p0:String}, `value`, NULL)), 'Dynamic') AS `tier` FROM `db`.`user_kv_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__ukv` ON `__ukv`.`user_id` = `events`.`user_id`
WHERE cast(`__ukv`.`tier` AS STRING) = 'gold'
-- p0 = "tier"


-- next statement
-- session column
SELECT count(*) AS count
FROM events LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events`.`session_id`
WHERE `__s`.`duration` > 0



-- next statement
-- group property
SELECT count(*) AS count
FROM events LEFT JOIN (SELECT `group_key`, JSONExtract(any_value(if(`key` = {p0:String}, `value`, NULL)), 'Dynamic') AS `name` FROM `db`.`groups` WHERE `group_type_index` = 0 AND `key` IN ({p0:String}) GROUP BY `group_key`) AS `__g0` ON `__g0`.`group_key` = `events`.`group_0`
WHERE cast(`__g0`.`name` AS STRING) = 'Acme'
-- p0 = "name"


-- next statement
-- dashboard filters
SELECT count(*) AS count
FROM events
WHERE 1



-- next statement
-- nested groups
SELECT count(*) AS count
FROM events
WHERE events.event = 'signup' OR (events.event = 'purchase' AND cast(`events`.`properties`.`plan` AS STRING) = 'pro')


