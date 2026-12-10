SELECT sp.trace_id AS trace_id, cast(unix_timestamp(min(sp.ts)) * 1000 AS BIGINT) AS st
FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64}))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64}) AND (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64}))
GROUP BY sp.trace_id
HAVING coalesce(sum(CASE WHEN ((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64}) THEN 1 ELSE 0 END), 0) > 0
ORDER BY st DESC, trace_id DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 20
-- p0 = "a"
-- p1 = "b"
-- p2 = 1000000000
-- to = 1793534400000


-- next statement
SELECT sp.trace_id, sp.span_id, sp.parent_span_id, sp.name, sp.service_name, cast(sp.start_ns AS STRING),
       cast(sp.duration_ns AS STRING), sp.status_code, sp.kind, (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64})) AS f0
FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64}))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64}) AND sp.trace_id IN {traces:Array(String)} AND (((t.root_name = {p0:String} AND t.root_service = {p1:String}) AND ((t.e - t.s) * 1000000) > {p2:Int64}) OR sp.parent_span_id = '')
ORDER BY sp.trace_id, sp.start_ns, sp.span_id LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "a"
-- p1 = "b"
-- p2 = 1000000000
-- rows = 1001
-- to = 1793534400000
-- traces = ["5b8efff798038103d269b633813fc60c"]

