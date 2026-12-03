-- round(properties.amount / 100, 2)
SELECT round(toFloat64OrNull(toString(`events`.`properties`.`amount`)) / 100, 2) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- if(properties.amount > 500, 'big', 'small')
SELECT if(toFloat64OrNull(toString(`events`.`properties`.`amount`)) > 500, 'big', 'small') AS v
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
SELECT upper(trimBoth(event)) AS v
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
SELECT lengthUTF8(event) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- year(timestamp)
SELECT toYear(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- month(timestamp, 'Europe/Rome')
SELECT toMonth(timestamp, 'Europe/Rome') AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- day(timestamp)
SELECT toDayOfMonth(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- weekday(timestamp)
SELECT toDayOfWeek(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- hour(timestamp)
SELECT toHour(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- dateDiff('day', timestamp, toDate('2026-03-10'))
SELECT dateDiff('day', timestamp, toDate('2026-03-10')) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- extract(event, 'p(u)r')
SELECT regexpExtract(event, 'p(u)r', 1) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- coalesce(properties.plan, 'none')
SELECT coalesce(toString(`events`.`properties`.`plan`), 'none') AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- abs(properties.amount - 1000)
SELECT abs(toFloat64OrNull(toString(`events`.`properties`.`amount`)) - 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- floor(properties.amount / 1000)
SELECT floor(toFloat64OrNull(toString(`events`.`properties`.`amount`)) / 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- ceil(properties.amount / 1000)
SELECT ceil(toFloat64OrNull(toString(`events`.`properties`.`amount`)) / 1000) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- (properties.amount + 50) * 2
SELECT (toFloat64OrNull(toString(`events`.`properties`.`amount`)) + 50) * 2 AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC



-- next statement
-- toDate(timestamp)
SELECT toDate(timestamp) AS v
FROM events
WHERE event = 'purchase'
ORDER BY v ASC


