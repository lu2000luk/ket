SELECT sum(cx) AS conversions, sum(tx) AS touchpoints
FROM (
  SELECT greatest(count(), 500) - 500 AS cx, 0 AS tx FROM (SELECT 'c0' AS cid, 'c0' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c1' AS cid, 'c1' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c10' AS cid, 'c10' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c2' AS cid, 'c2' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c3' AS cid, 'c3' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts) GROUP BY u
  UNION ALL
  SELECT 0 AS cx, greatest(count(), 500) - 500 AS tx FROM (SELECT 'c0' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -960) AS st, 'Paid' AS chan, 'c0:0' AS tv
  UNION ALL
  SELECT 'c1' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -5) AS st, 'Paid' AS chan, 'c1:0' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -170) AS st, 'Paid' AS chan, 'c10:0' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -153) AS st, 'Direct' AS chan, 'c10:1' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -136) AS st, 'Paid' AS chan, 'c10:2' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -119) AS st, 'Paid' AS chan, 'c10:3' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -102) AS st, 'Direct' AS chan, 'c10:4' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -85) AS st, 'Paid' AS chan, 'c10:5' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -68) AS st, 'Paid' AS chan, 'c10:6' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -51) AS st, 'Direct' AS chan, 'c10:7' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -34) AS st, 'Paid' AS chan, 'c10:8' AS tv
  UNION ALL
  SELECT 'c10' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -17) AS st, 'Paid' AS chan, 'c10:9' AS tv
  UNION ALL
  SELECT 'c2' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -30) AS st, 'Email' AS chan, 'c2:0' AS tv
  UNION ALL
  SELECT 'c2' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -2) AS st, 'Paid' AS chan, 'c2:1' AS tv
  UNION ALL
  SELECT 'c3' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -100) AS st, 'Paid' AS chan, 'c3:0' AS tv
  UNION ALL
  SELECT 'c3' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -50) AS st, 'Email' AS chan, 'c3:1' AS tv
  UNION ALL
  SELECT 'c3' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -1) AS st, 'Direct' AS chan, 'c3:2' AS tv) GROUP BY u
)



