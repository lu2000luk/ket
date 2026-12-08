SELECT sp.trace_id AS trace_id, toUnixTimestamp64Milli(min(sp.ts)) AS st
FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
         arg_min(root_service, root_service__k) AS root_service, arg_min(root_name, root_name__k) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
    AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64}))
GROUP BY sp.trace_id
HAVING countIf(((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64})) > 0
ORDER BY st DESC, trace_id DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 20
-- p0 = "a"
-- p1 = "b"
-- p2 = 1000000000
-- to = 1793534400000


-- next statement
SELECT sp.trace_id, sp.span_id, sp.parent_span_id, sp.name, sp.service_name, toString(sp.start_ns),
       toString(sp.duration_ns), sp.status_code, sp.kind, (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64})) AS f0
FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, toUnixTimestamp64Milli(min(start_ts)) AS s, toUnixTimestamp64Milli(max(end_ts)) AS e,
         arg_min(root_service, root_service__k) AS root_service, arg_min(root_name, root_name__k) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, toString(max(user_id)) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= toDate(fromUnixTimestamp64Milli({from:Int64}, 'UTC'))
    AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND sp.trace_id IN {traces:Array(String)} AND (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64}) OR sp.parent_span_id = '')
ORDER BY sp.trace_id, sp.start_ns, sp.span_id LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "a"
-- p1 = "b"
-- p2 = 1000000000
-- rows = 1001
-- to = 1793534400000
-- traces = ["5b8efff798038103d269b633813fc60c"]

