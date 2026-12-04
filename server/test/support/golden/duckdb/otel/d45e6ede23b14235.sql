SELECT floor(log2(greatest(e - s, 1))) AS b, count() AS n FROM (
  SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
         arg_min(root_service, root_service__k) AS root_service, arg_min(root_name, root_name__k) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u, countIf(user_id = {user:UUID}) AS mine
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
    AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
  GROUP BY trace_id
) AS t
WHERE s >= {from:Int64} AND s < {to:Int64} AND root_service = {service:String} AND positionCaseInsensitiveUTF8(root_name, {q:String}) > 0 AND e - s >= {min_d:Int64} AND e - s <= {max_d:Int64} AND errors > 0 AND mine > 0 AND trace_id = {trace:String}
GROUP BY b

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- max_d = 5000
-- min_d = 10
-- q = "cart"
-- service = "checkout"
-- to = 1793534400000
-- trace = "5b8efff798038103d269b633813fc60c"
-- user = "0193f1c2-0000-7000-8000-000000000001"

