-- every measure by day and country
SELECT toStartOfDay(events.timestamp) AS day, toString(`__up`.`country`) AS Country, count() AS count, countIf(toFloat64OrNull(toString(`events`.`properties`.`amount`)) > 500) AS count_if, uniqExact(events.user_id) AS Buyers, sum(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS sum_amount, avg(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS avg_amount, min(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS min_amount, max(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS max_amount, quantile(0.5)(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS median_amount, quantile(0.75)(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS p75_amount, quantile(0.9)(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS p90_amount, quantile(0.95)(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS p95_amount, quantile(0.99)(toFloat64OrNull(toString(`events`.`properties`.`amount`))) AS p99_amount
FROM events LEFT JOIN (SELECT `user_id`, JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `country` FROM `db`.`user_properties_latest` WHERE `key` IN ({p0:String}) GROUP BY `user_id`) AS `__up` ON `__up`.`user_id` = `events`.`user_id`
GROUP BY toStartOfDay(events.timestamp), toString(`__up`.`country`)
HAVING count() > 0
ORDER BY day ASC, Buyers DESC
LIMIT 100
-- p0 = "country"


-- next statement
-- group by a formula
SELECT upper(events.event) AS Event, count() AS count
FROM events
GROUP BY upper(events.event)
ORDER BY Event ASC



-- next statement
-- raw columns
SELECT timestamp, `events`.`properties`.`plan` AS Plan, coalesce(`__s`.`duration`, 0) AS Duration, `__g0`.`name`
FROM events LEFT JOIN `db`.`sessions` AS `__s` ON `__s`.`session_id` = `events`.`session_id` LEFT JOIN (SELECT `group_key`, JSONExtract(anyIf(`value`, `key` = {p0:String}), 'Dynamic') AS `name` FROM `db`.`groups` WHERE `group_type_index` = 0 AND `key` IN ({p0:String}) GROUP BY `group_key`) AS `__g0` ON `__g0`.`group_key` = `events`.`group_0`
ORDER BY timestamp DESC
LIMIT 10
-- p0 = "name"


-- next statement
-- users with their events
SELECT users.user_id, their_events.count
FROM users
LEFT JOIN (SELECT user_id, toNullable(count()) AS count, toNullable(max(timestamp)) AS last_event FROM events WHERE timestamp >= (now64() - INTERVAL 3650 DAY) GROUP BY user_id) AS their_events USING (user_id)
ORDER BY their_events.count DESC, users.user_id ASC
LIMIT 10



-- next statement
-- sessions with their events
SELECT sessions.session_id, evs.count
FROM sessions
LEFT JOIN (SELECT session_id, toNullable(count()) AS count FROM events GROUP BY session_id) AS evs USING (session_id)



-- next statement
-- users' crashes, feedback and AI requests
SELECT sum(their_crashes.count) AS sum_count, avg(their_feedback.avg_rating) AS avg_avg_rating, sum(their_ai_requests.sum_cost_micros) AS sum_sum_cost_micros
FROM users
LEFT JOIN (SELECT user_id, toNullable(count()) AS count FROM crashes GROUP BY user_id) AS their_crashes USING (user_id)
LEFT JOIN (SELECT user_id, toNullable(avg(rating)) AS avg_rating FROM feedback GROUP BY user_id) AS their_feedback USING (user_id)
LEFT JOIN (SELECT user_id, toNullable(sum(cost_micros)) AS sum_cost_micros FROM ai_requests GROUP BY user_id) AS their_ai_requests USING (user_id)



-- next statement
-- the conversation
SELECT ai_requests.conversation_id, their_conversation.count
FROM ai_requests
LEFT JOIN (SELECT conversation_id, toNullable(count()) AS count FROM ai_requests GROUP BY conversation_id) AS their_conversation USING (conversation_id)
WHERE their_conversation.count > 1



-- next statement
-- array has
SELECT count() AS count
FROM feedback
WHERE has(feedback.tags, 'bug')



-- next statement
-- array has_any
SELECT count() AS count
FROM feedback
WHERE hasAny(feedback.tags, ['bug', 'ui'])



-- next statement
-- bucket minute
SELECT toStartOfMinute(events.timestamp) AS minute, count() AS count
FROM events
GROUP BY toStartOfMinute(events.timestamp)



-- next statement
-- bucket hour
SELECT toStartOfHour(events.timestamp, 'Europe/Rome') AS hour, count() AS count
FROM events
GROUP BY toStartOfHour(events.timestamp, 'Europe/Rome')



-- next statement
-- bucket day
SELECT toStartOfDay(events.timestamp) AS day, count() AS count
FROM events
GROUP BY toStartOfDay(events.timestamp)



-- next statement
-- bucket week
SELECT toStartOfWeek(events.timestamp, 1, 'Asia/Kolkata') AS week, count() AS count
FROM events
GROUP BY toStartOfWeek(events.timestamp, 1, 'Asia/Kolkata')



-- next statement
-- bucket month
SELECT toStartOfMonth(events.timestamp, 'America/New_York') AS month, count() AS count
FROM events
GROUP BY toStartOfMonth(events.timestamp, 'America/New_York')



-- next statement
-- bucket year
SELECT toStartOfYear(events.timestamp) AS year, count() AS count
FROM events
GROUP BY toStartOfYear(events.timestamp)


