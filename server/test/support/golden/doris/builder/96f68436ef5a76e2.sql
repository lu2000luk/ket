-- every measure by day and country
SELECT date_trunc(events.timestamp, 'day') AS day, cast(`__up`.`country` AS STRING) AS Country, count(*) AS count, coalesce(sum(CASE WHEN cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) > 500 THEN 1 ELSE 0 END), 0) AS count_if, count(DISTINCT events.user_id) AS Buyers, sum(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE)) AS sum_amount, avg(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE)) AS avg_amount, min(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE)) AS min_amount, max(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE)) AS max_amount, percentile_approx(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE), 0.5) AS median_amount, percentile_approx(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE), 0.75) AS p75_amount, percentile_approx(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE), 0.9) AS p90_amount, percentile_approx(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE), 0.95) AS p95_amount, percentile_approx(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE), 0.99) AS p99_amount
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(any_value(if(`key` = {p0:String}, `value`, NULL)), 'Dynamic') AS `country` FROM `db`.`user_properties_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__up` ON `__up`.`user_id` = `events`.`user_id`
GROUP BY date_trunc(events.timestamp, 'day'), cast(`__up`.`country` AS STRING)
HAVING count(*) > 0
ORDER BY day ASC, Buyers DESC
LIMIT 100
-- p0 = "country"


-- next statement
-- group by a formula
SELECT upper(events.event) AS Event, count(*) AS count
FROM events
GROUP BY upper(events.event)
ORDER BY Event ASC



-- next statement
-- raw columns
SELECT timestamp, `events`.`properties`.`plan` AS Plan, coalesce(`__s`.`duration`, 0) AS Duration, `__g0`.`name`
FROM events LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events`.`session_id` LEFT JOIN (SELECT `group_key`, JSONExtract(any_value(if(`key` = {p0:String}, `value`, NULL)), 'Dynamic') AS `name` FROM `db`.`groups` WHERE `group_type_index` = 0 AND `key` IN ({p0:String}) GROUP BY `group_key`) AS `__g0` ON `__g0`.`group_key` = `events`.`group_0`
ORDER BY timestamp DESC
LIMIT 10
-- p0 = "name"


-- next statement
-- users with their events
SELECT users.user_id, their_events.count
FROM users
LEFT JOIN (SELECT user_id, count(*) AS count, max(timestamp) AS last_event FROM events WHERE timestamp >= (now(3) - INTERVAL 3650 DAY) GROUP BY user_id) AS their_events USING (user_id)
ORDER BY their_events.count DESC, users.user_id ASC
LIMIT 10



-- next statement
-- sessions with their events
SELECT sessions.session_id, evs.count
FROM sessions
LEFT JOIN (SELECT session_id, count(*) AS count FROM events GROUP BY session_id) AS evs USING (session_id)



-- next statement
-- users' crashes, feedback and AI requests
SELECT sum(their_crashes.count) AS sum_count, avg(their_feedback.avg_rating) AS avg_avg_rating, sum(their_ai_requests.sum_cost_micros) AS sum_sum_cost_micros
FROM users
LEFT JOIN (SELECT user_id, count(*) AS count FROM crashes GROUP BY user_id) AS their_crashes USING (user_id)
LEFT JOIN (SELECT user_id, avg(rating) AS avg_rating FROM feedback GROUP BY user_id) AS their_feedback USING (user_id)
LEFT JOIN (SELECT user_id, sum(cost_micros) AS sum_cost_micros FROM ai_requests GROUP BY user_id) AS their_ai_requests USING (user_id)



-- next statement
-- the conversation
SELECT ai_requests.conversation_id, their_conversation.count
FROM ai_requests
LEFT JOIN (SELECT conversation_id, count(*) AS count FROM ai_requests GROUP BY conversation_id) AS their_conversation USING (conversation_id)
WHERE their_conversation.count > 1



-- next statement
-- array has
SELECT count(*) AS count
FROM feedback
WHERE array_contains(feedback.tags, 'bug')



-- next statement
-- array has_any
SELECT count(*) AS count
FROM feedback
WHERE arrays_overlap(feedback.tags, ['bug', 'ui'])



-- next statement
-- bucket minute
SELECT date_trunc(events.timestamp, 'minute') AS minute, count(*) AS count
FROM events
GROUP BY date_trunc(events.timestamp, 'minute')



-- next statement
-- bucket hour
SELECT convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'Europe/Rome'), 'hour'), 'Europe/Rome', 'UTC') AS hour, count(*) AS count
FROM events
GROUP BY convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'Europe/Rome'), 'hour'), 'Europe/Rome', 'UTC')



-- next statement
-- bucket day
SELECT date_trunc(events.timestamp, 'day') AS day, count(*) AS count
FROM events
GROUP BY date_trunc(events.timestamp, 'day')



-- next statement
-- bucket week
SELECT convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'Asia/Kolkata'), 'week'), 'Asia/Kolkata', 'UTC') AS week, count(*) AS count
FROM events
GROUP BY convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'Asia/Kolkata'), 'week'), 'Asia/Kolkata', 'UTC')



-- next statement
-- bucket month
SELECT convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'America/New_York'), 'month'), 'America/New_York', 'UTC') AS month, count(*) AS count
FROM events
GROUP BY convert_tz(date_trunc(convert_tz(events.timestamp, 'UTC', 'America/New_York'), 'month'), 'America/New_York', 'UTC')



-- next statement
-- bucket year
SELECT date_trunc(events.timestamp, 'year') AS year, count(*) AS count
FROM events
GROUP BY date_trunc(events.timestamp, 'year')


