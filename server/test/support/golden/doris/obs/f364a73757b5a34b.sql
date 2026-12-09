SELECT count(*) FROM (SELECT 1 AS one FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true LIMIT 10001) AS t
-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000


-- next statement
SELECT count(*) AS n, avg((duration_us / 1000)), max((duration_us / 1000)), min((duration_us / 1000)), coalesce(sum(CASE WHEN route != '' THEN 1 ELSE 0 END), 0), percentile_array((duration_us / 1000), [0.5, 0.95, 0.99]), count((duration_us / 1000)), min((duration_us / 1000)), max((duration_us / 1000)), avg((duration_us / 1000)), sum((duration_us / 1000)), sum(bytes_out), approx_count_distinct(route)
FROM ket.request_traces
WHERE env_id = {env:UUID} AND ts >= from_millisecond({q0:Int64}) AND true
LIMIT 65537

-- env = "00000000-0000-0000-0000-000000000001"
-- q0 = 1790899200000

