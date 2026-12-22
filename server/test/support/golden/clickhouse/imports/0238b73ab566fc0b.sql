SELECT metric, 0 AS t,
  sum(value) AS total, count(*) AS n
FROM ket.imported_aggregates FINAL
WHERE env_id = {env:UUID} AND metric IN {metrics:Array(String)} AND (bucket_start >= {hour:DateTime64(3)} OR (bucket_seconds >= 86400 AND bucket_start >= {day:DateTime64(3)})) AND bucket_start < {to:DateTime64(3)}
GROUP BY metric, t
ORDER BY metric, t
LIMIT 50001

-- day = ~U[2026-12-21 00:00:00.000Z]
-- env = "00000000-0000-0000-0000-0000000000e1"
-- hour = ~U[2026-12-21 10:00:00.000Z]
-- metrics = ["cap.verified", "cap.challenges", "cap.avg_latency"]
-- to = ~U[2026-12-22 10:20:00.000Z]
-- tz = "UTC"

