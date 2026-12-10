SELECT intDiv(s - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64} AS b, root_service AS g, count() AS n, countIf(errors > 0) AS err, quantile_cont(e - s, [0.5, 0.95, 0.99]) AS qs FROM (
  SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
         arg_min(root_service, root_service__k) AS root_service, arg_min(root_name, root_name__k) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
    AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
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

