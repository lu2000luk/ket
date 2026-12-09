SELECT ((s - {from:Int64}) DIV ({step:Int64})) * {step:Int64} + {from:Int64} AS b, root_service AS g, count(*) AS n, coalesce(sum(CASE WHEN errors > 0 THEN 1 ELSE 0 END), 0) AS err, percentile_array(e - s, [0.5, 0.95, 0.99]) AS qs FROM (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64}))
  GROUP BY trace_id
) AS t
WHERE s >= {from:Int64} AND s < {to:Int64} AND root_service = {service:String} AND root_name = {name:String} AND e - s >= {min_d:Int64} AND errors > 0
GROUP BY b, g
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- min_d = 10
-- name = "POST /cart"
-- rows = 20000
-- service = "checkout"
-- step = 60000
-- to = 1793534400000

