SELECT cid, model, mtouch, credit FROM (SELECT cid, u, ts, struct_element(m, 1) AS model, struct_element(m, 2) AS mtouch, struct_element(m, 3) AS credit
  FROM (
    SELECT *, sum(ok) OVER (PARTITION BY cid) AS n, sum(okd) OVER (PARTITION BY cid) AS nd,
           sum(w) OVER (PARTITION BY cid) AS ws,
           row_number() OVER (PARTITION BY cid ORDER BY ok DESC, st, tv) AS rk,
           row_number() OVER (PARTITION BY cid ORDER BY okd DESC, st DESC, tv) AS rkd
      FROM (
        SELECT c.cid AS cid, c.u AS u, c.ts AS ts,
               t.tv AS tv, t.st AS st, if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), 1, 0) AS ok,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30) AND t.chan != 'Direct', 1, 0) AS okd,
               if(t.st <= c.ts AND t.st >= days_add(c.ts, -30), pow(2, -(timestampdiff(SECOND, t.st, c.ts)) / 604800.0), 0) AS w
          FROM (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY ts DESC, cid DESC) AS cap_rn FROM (SELECT 'c0' AS cid, 'c0' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c1' AS cid, 'c1' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c10' AS cid, 'c10' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c2' AS cid, 'c2' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts
  UNION ALL
  SELECT 'c3' AS cid, 'c3' AS u, cast('2026-05-10 00:00:00' AS DATETIME(3)) AS ts) AS _ket_d1) AS _ket_d2 WHERE cap_rn <= 500) AS c
          LEFT JOIN (SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY u ORDER BY st DESC, tv) AS cap_rn FROM (SELECT 'c0' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -960) AS st, 'Paid' AS chan, 'c0:0' AS tv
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
  SELECT 'c3' AS u, hours_add(cast('2026-05-10 00:00:00' AS DATETIME(3)), -1) AS st, 'Direct' AS chan, 'c3:2' AS tv) AS _ket_d3) AS _ket_d4 WHERE cap_rn <= 500) AS t ON t.u = c.u
      ) AS _ket_d5
  ) AS _ket_d6
  LATERAL VIEW explode([struct('first_touch', if(n > 0, tv, 'Direct'), cast(if(rk = 1, 1, 0) AS DOUBLE)), struct('last_touch', if(n > 0, tv, 'Direct'), cast(if(rk = greatest(n, 1), 1, 0) AS DOUBLE)), struct('last_non_direct', if(nd > 0, tv, 'Direct'), cast(if(nd > 0, if(rkd = 1, 1, 0), if(rk = 1, 1, 0)) AS DOUBLE)), struct('linear', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), ok / n) AS DOUBLE)), struct('time_decay', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), w / ws) AS DOUBLE)), struct('position_based', if(n > 0, tv, 'Direct'), cast(if(n = 0, if(rk = 1, 1, 0), ok * CASE WHEN n = 1 THEN 1 WHEN n = 2 THEN 0.5 WHEN rk = 1 OR rk = n THEN 0.4 ELSE 0.2 / greatest(n - 2.0, 1.0) END) AS DOUBLE))]) t_m AS m
  WHERE struct_element(m, 3) > 0) AS _ket_d7 ORDER BY cid, model, mtouch


