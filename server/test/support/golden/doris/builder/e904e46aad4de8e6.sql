-- round(properties.amount / 100, 2)
SELECT round(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) / 100, 2) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- if(properties.amount > 500, 'big', 'small')
SELECT if(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) > 500, 'big', 'small') AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- lower(event)
SELECT lower(event) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- upper(trim(event))
SELECT upper(trim(event)) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- concat(event, '-x')
SELECT concat(event, '-x') AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- substring(event, 1, 3)
SELECT substring(event, 1, 3) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- length(event)
SELECT char_length(event) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- year(timestamp)
SELECT year(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- month(timestamp, 'Europe/Rome')
SELECT month(convert_tz(timestamp, 'UTC', 'Europe/Rome')) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- day(timestamp)
SELECT day(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- weekday(timestamp)
SELECT (weekday(timestamp) + 1) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- hour(timestamp)
SELECT hour(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- dateDiff('day', timestamp, toDate('2026-03-10'))
SELECT datediff(to_date(to_date('2026-03-10')), to_date(timestamp)) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- extract(event, 'p(u)r')
SELECT regexp_extract(event, 'p(u)r', 1) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- coalesce(properties.plan, 'none')
SELECT coalesce(cast(`events`.`properties`.`plan` AS STRING), 'none') AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- abs(properties.amount - 1000)
SELECT abs(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) - 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- floor(properties.amount / 1000)
SELECT floor(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) / 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- ceil(properties.amount / 1000)
SELECT ceil(cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) / 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- (properties.amount + 50) * 2
SELECT (cast(cast(`events`.`properties`.`amount` AS STRING) AS DOUBLE) + 50) * 2 AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- toDate(timestamp)
SELECT to_date(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC


