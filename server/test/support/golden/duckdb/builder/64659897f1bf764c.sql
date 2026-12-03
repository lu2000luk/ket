-- text eq
SELECT count() AS count
FROM events
WHERE events.event = 'purchase'



-- next statement
-- text neq
SELECT count() AS count
FROM events
WHERE events.event != 'purchase'



-- next statement
-- text contains
SELECT count() AS count
FROM events
WHERE positionCaseInsensitiveUTF8(events.event, 'URCH') > 0



-- next statement
-- text not_contains
SELECT count() AS count
FROM events
WHERE positionCaseInsensitiveUTF8(events.event, 'urch') = 0



-- next statement
-- text starts_with
SELECT count() AS count
FROM events
WHERE startsWith(events.event, 'sign')



-- next statement
-- text ends_with
SELECT count() AS count
FROM events
WHERE endsWith(events.event, 'view')



-- next statement
-- text regex
SELECT count() AS count
FROM events
WHERE match(events.event, '^p.*e$')



-- next statement
-- text in
SELECT count() AS count
FROM events
WHERE events.event IN ('view', 'signup')



-- next statement
-- text nin
SELECT count() AS count
FROM events
WHERE events.event NOT IN ('view')



-- next statement
-- property is_set
SELECT count() AS count
FROM events
WHERE `events`.`properties`.`plan` IS NOT NULL



-- next statement
-- property is_not_set
SELECT count() AS count
FROM events
WHERE `events`.`properties`.`plan` IS NULL



-- next statement
-- property text eq
SELECT count() AS count
FROM events
WHERE toString(`events`.`properties`.`plan`) = 'pro'



-- next statement
-- property text in
SELECT count() AS count
FROM events
WHERE toString(`events`.`properties`.`plan`) IN ('pro', 'free')



-- next statement
-- property contains
SELECT count() AS count
FROM events
WHERE positionCaseInsensitiveUTF8(toString(`events`.`properties`.`plan`), 'RO') > 0



-- next statement
-- number gt
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) > 500



-- next statement
-- number gte
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) >= 300



-- next statement
-- number lt
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) < 1000



-- next statement
-- number lte
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) <= 300



-- next statement
-- number eq
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) = 300



-- next statement
-- number neq
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) != 300



-- next statement
-- number between
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) BETWEEN 100 AND 2000



-- next statement
-- number in
SELECT count() AS count
FROM events
WHERE toFloat64OrNull(toString(`events`.`properties`.`amount`)) IN (300, 1250)



-- next statement
-- time in_last
SELECT count() AS count
FROM events
WHERE events.timestamp >= (now64() - INTERVAL 3650 DAY)



-- next statement
-- time in_last, nothing
SELECT count() AS count
FROM events
WHERE events.timestamp >= (now64() - INTERVAL 1 MINUTE)



-- next statement
-- time between
SELECT count() AS count
FROM events
WHERE events.timestamp BETWEEN '2026-03-01' AND '2026-03-01 23:59:59'



-- next statement
-- time before
SELECT count() AS count
FROM events
WHERE events.timestamp < '2026-03-02'



-- next statement
-- time after
SELECT count() AS count
FROM events
WHERE events.timestamp > '2026-03-02 05:00:00'



-- next statement
-- time on
SELECT count() AS count
FROM events
WHERE toDate(events.timestamp) = '2026-03-02'



-- next statement
-- time on, in a zone
SELECT count() AS count
FROM events
WHERE toDate(events.timestamp, 'America/New_York') = '2026-03-02'



-- next statement
-- time this day
SELECT count() AS count
FROM events
WHERE toStartOfDay(events.timestamp) = toStartOfDay(now64())



-- next statement
-- time this week, in a zone
SELECT count() AS count
FROM events
WHERE toStartOfWeek(events.timestamp, 1, 'Europe/Rome') = toStartOfWeek(now64(), 1, 'Europe/Rome')



-- next statement
-- time in_range
SELECT count() AS count
FROM events
WHERE events.timestamp BETWEEN fromUnixTimestamp64Milli({p0:Int64}, 'UTC') AND fromUnixTimestamp64Milli({p1:Int64}, 'UTC')
-- p0 = 1772323200000
-- p1 = 1772409600000


-- next statement
-- boolean column is_false
SELECT count() AS count
FROM events
WHERE toUInt8(events.is_bot) = 0



-- next statement
-- boolean column is_true
SELECT count() AS count
FROM events
WHERE toUInt8(events.is_bot) = 1



-- next statement
-- boolean property is_true
SELECT count() AS count
FROM events
WHERE toString(`events`.`properties`.`vip`) = 'true'



-- next statement
-- id eq
SELECT count() AS count
FROM events
WHERE events.user_id = {p0:UUID}
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- id in
SELECT count() AS count
FROM events
WHERE events.user_id IN ({p0:UUID}, {p1:UUID})
-- p0 = "00000000-0000-0000-0000-000000000001"
-- p1 = "00000000-0000-0000-0000-000000000002"


-- next statement
-- cohort
SELECT count() AS count
FROM events
WHERE (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- not in cohort
SELECT count() AS count
FROM events
WHERE NOT (`events`.`user_id` IN (SELECT `user_id` FROM `db`.`cohort_members` WHERE `cohort_id` = {p0:UUID} AND `is_deleted` = 0))
-- p0 = "00000000-0000-0000-0000-000000000001"


-- next statement
-- user property
SELECT count() AS count
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `country` FROM `db`.`user_properties_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__up` ON `__up`.`user_id` = `events`.`user_id`
WHERE toString(`__up`.`country`) = 'IT'
-- p0 = "country"


-- next statement
-- user kv
SELECT count() AS count
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `tier` FROM `db`.`user_kv_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__ukv` ON `__ukv`.`user_id` = `events`.`user_id`
WHERE toString(`__ukv`.`tier`) = 'gold'
-- p0 = "tier"


-- next statement
-- session column
SELECT count() AS count
FROM events LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events`.`session_id`
WHERE `__s`.`duration` > 0



-- next statement
-- group property
SELECT count() AS count
FROM events LEFT JOIN (SELECT `group_key`, JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `name` FROM `db`.`groups` WHERE `group_type_index` = 0 AND `key` IN ({p0:String}) GROUP BY `group_key`) AS `__g0` ON `__g0`.`group_key` = `events`.`group_0`
WHERE toString(`__g0`.`name`) = 'Acme'
-- p0 = "name"


-- next statement
-- dashboard filters
SELECT count() AS count
FROM events
WHERE 1



-- next statement
-- nested groups
SELECT count() AS count
FROM events
WHERE events.event = 'signup' OR (events.event = 'purchase' AND toString(`events`.`properties`.`plan`) = 'pro')


