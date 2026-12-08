SELECT cid, model, mtouch, credit FROM (SELECT cid, u, ts, m.1 AS model, m.2 AS mtouch, m.3 AS credit
  FROM (
    SELECT *, sum(ok) OVER (PARTITION BY cid) AS n, sum(okd) OVER (PARTITION BY cid) AS nd,
           sum(w) OVER (PARTITION BY cid) AS ws,
           row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, tv) AS rk,
           row_number() OVER (PARTITION BY cid ORDER BY okd DESC, st DESC, tv) AS rkd
      FROM (
        SELECT c.cid AS cid, c.u AS u, c.ts AS ts,
               t.tv AS tv, t.st AS st, if(t.st <= c.ts AND t.st >= addDays(c.ts, -30), 1, 0) AS ok,
               if(t.st <= c.ts AND t.st >= addDays(c.ts, -30) AND t.chan != 'Direct', 1, 0) AS okd,
               if(t.st <= c.ts AND t.st >= addDays(c.ts, -30), pow(2, -(date_diff('second', t.st, c.ts)) / 604800.0), 0) AS w
          FROM (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY ts DESC, cid DESC) AS cap_rn FROM (SELECT 'c0' AS cid, 'c0' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c1' AS cid, 'c1' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c10' AS cid, 'c10' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c2' AS cid, 'c2' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts
  UNION ALL
  SELECT 'c3' AS cid, 'c3' AS u, toDateTime64('2026-05-10 00:00:00', 3, 'UTC') AS ts)) WHERE cap_rn <= 500) AS c
          LEFT JOIN (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY st DESC, tv) AS cap_rn FROM (SELECT 'c0' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -960) AS st, 'Paid' AS chan, 'c0:0' AS tv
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
  SELECT 'c3' AS u, addHours(toDateTime64('2026-05-10 00:00:00', 3, 'UTC'), -1) AS st, 'Direct' AS chan, 'c3:2' AS tv)) WHERE cap_rn <= 500) AS t ON t.u = c.u
      )
  )
  CROSS JOIN unnest([('first_touch', if(n > 0, tv, 'Direct'), toFloat64(if(rk = 1, 1, 0))), ('last_touch', if(n > 0, tv, 'Direct'), toFloat64(if(rk = greatest(n, 1), 1, 0))), ('last_non_direct', if(nd > 0, tv, 'Direct'), toFloat64(if(nd > 0, if(rkd = 1, 1, 0), if(rk = 1, 1, 0)))), ('linear', if(n > 0, tv, 'Direct'), toFloat64(if(n = 0, if(rk = 1, 1, 0), ok / n))), ('time_decay', if(n > 0, tv, 'Direct'), toFloat64(if(n = 0, if(rk = 1, 1, 0), w / ws))), ('position_based', if(n > 0, tv, 'Direct'), toFloat64(if(n = 0, if(rk = 1, 1, 0), ok * multiIf(n = 1, 1, n = 2, 0.5, rk = 1 OR rk = n, 0.4, 0.2 / greatest(n - 2.0, 1.0)))))]) AS _aj_m(m)
  WHERE m.3 > 0) ORDER BY cid, model, mtouch


