SELECT sp.trace_id AS trace_id, cast(unix_timestamp(min(sp.ts)) * 1000 AS BIGINT) AS st
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64}) AND ((((sp.name = {p0:String} AND sp.kind = {p1:Int64}) AND sp.status_code = {p2:Int64}) AND sp.duration_ns <= {p3:Int64}))
GROUP BY sp.trace_id
HAVING coalesce(sum(CASE WHEN (((sp.name = {p0:String} AND sp.kind = {p1:Int64}) AND sp.status_code = {p2:Int64}) AND sp.duration_ns <= {p3:Int64}) THEN 1 ELSE 0 END), 0) > 0
ORDER BY st DESC, trace_id DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 20
-- p0 = "a"
-- p1 = 2
-- p2 = 0
-- p3 = 10000
-- to = 1793534400000


-- next statement
SELECT sp.trace_id, sp.span_id, sp.parent_span_id, sp.name, sp.service_name, cast(sp.start_ns AS STRING),
       cast(sp.duration_ns AS STRING), sp.status_code, sp.kind, ((((sp.name = {p0:String} AND sp.kind = {p1:Int64}) AND sp.status_code = {p2:Int64}) AND sp.duration_ns <= {p3:Int64})) AS f0
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64}) AND sp.trace_id IN {traces:Array(String)} AND ((((sp.name = {p0:String} AND sp.kind = {p1:Int64}) AND sp.status_code = {p2:Int64}) AND sp.duration_ns <= {p3:Int64}) OR sp.parent_span_id = '')
ORDER BY sp.trace_id, sp.start_ns, sp.span_id LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "a"
-- p1 = 2
-- p2 = 0
-- p3 = 10000
-- rows = 1001
-- to = 1793534400000
-- traces = ["5b8efff798038103d269b633813fc60c"]

