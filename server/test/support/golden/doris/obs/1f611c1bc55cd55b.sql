SELECT count(*) FROM (SELECT 1 AS one FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count(*) AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT milliseconds_diff(cast(convert_tz(date_trunc(convert_tz(ts, 'UTC', {tz:String}), 'day'), {tz:String}, 'UTC') AS DATETIME(3)), '1970-01-01 00:00:00') AS k0, count(*) AS n
FROM ket.otel_logs
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true
GROUP BY k0
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000
-- tz = "UTC"

