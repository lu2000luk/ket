SELECT sum(cx) AS conversions, sum(tx) AS touchpoints
FROM (
  SELECT greatest(count(*), 500) - 500 AS cx, 0 AS tx FROM (SELECT 'c0' AS cid, 'c0' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c1' AS cid, 'c1' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c10' AS cid, 'c10' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c2' AS cid, 'c2' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c3' AS cid, 'c3' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts) AS _ket_d1 GROUP BY u
  UNION ALL
  SELECT 0 AS cx, greatest(count(*), 500) - 500 AS tx FROM (SELECT 'c0' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -960) AS st, 'Paid' AS chan, 'c0:0' AS tv
  UNION ALL
  SELECT 'c1' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -5) AS st, 'Paid' AS chan, 'c1:0' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -170) AS st, 'Paid' AS chan, 'c10:0' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -153) AS st, 'Direct' AS chan, 'c10:1' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -136) AS st, 'Paid' AS chan, 'c10:2' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -119) AS st, 'Paid' AS chan, 'c10:3' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -102) AS st, 'Direct' AS chan, 'c10:4' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -85) AS st, 'Paid' AS chan, 'c10:5' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -68) AS st, 'Paid' AS chan, 'c10:6' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -51) AS st, 'Direct' AS chan, 'c10:7' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -34) AS st, 'Paid' AS chan, 'c10:8' AS tv
  UNION ALL
  SELECT 'c10' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -17) AS st, 'Paid' AS chan, 'c10:9' AS tv
  UNION ALL
  SELECT 'c2' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -30) AS st, 'Email' AS chan, 'c2:0' AS tv
  UNION ALL
  SELECT 'c2' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -2) AS st, 'Paid' AS chan, 'c2:1' AS tv
  UNION ALL
  SELECT 'c3' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -100) AS st, 'Paid' AS chan, 'c3:0' AS tv
  UNION ALL
  SELECT 'c3' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -50) AS st, 'Email' AS chan, 'c3:1' AS tv
  UNION ALL
  SELECT 'c3' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -1) AS st, 'Direct' AS chan, 'c3:2' AS tv) AS _ket_d2 GROUP BY u
) AS _ket_d3



