SELECT v FROM (
  SELECT DISTINCT t.root_name AS v
  FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
         arg_min(root_service, root_service__k) AS root_service, arg_min(root_name, root_name__k) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
    AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
  WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

