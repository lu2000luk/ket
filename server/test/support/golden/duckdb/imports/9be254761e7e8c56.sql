SELECT metric, epoch_ms(CAST(CAST(timezone({tz:String}, date_trunc('day', timezone({tz:String}, CAST(bucket_start AS TIMESTAMP) AT TIME ZONE 'UTC'))) AS TIMESTAMP) AS TIMESTAMP)) AS t, json_extract_string(dims, '$."country"') AS g0, integration_id AS g1,
  sum(value) AS total, count(*) AS n
FROM ket.imported_aggregates
WHERE env_id = {env:UUID} AND metric IN {metrics:Array(String)} AND (bucket_start >= {hour:DateTime64(3)} OR (bucket_seconds >= 86400 AND bucket_start >= {day:DateTime64(3)})) AND bucket_start < {to:DateTime64(3)} AND json_extract_string(dims, '$."site_key"') IN {f0:Array(String)}
GROUP BY metric, t, g0, g1
ORDER BY metric, t, g0, g1
LIMIT 50001

-- day = ~U[2026-12-21 00:00:00.000Z]
-- env = "00000000-0000-0000-0000-0000000000e1"
-- f0 = ["k1"]
-- hour = ~U[2026-12-21 10:00:00.000Z]
-- metrics = ["cap.country"]
-- to = ~U[2026-12-22 10:20:00.000Z]
-- tz = "UTC"

