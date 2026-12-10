SELECT sp.trace_id AS trace_id, toUnixTimestamp64Milli(min(sp.ts)) AS st
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND ((toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) > {p0:Float64} AND toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) <= {p1:Float64}))
GROUP BY sp.trace_id
HAVING countIf((toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) > {p0:Float64} AND toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) <= {p1:Float64})) > 0
ORDER BY st DESC, trace_id DESC LIMIT {limit:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- limit = 20
-- p0 = 0.5
-- p1 = 1.25
-- to = 1793534400000


-- next statement
SELECT sp.trace_id, sp.span_id, sp.parent_span_id, sp.name, sp.service_name, toString(sp.start_ns),
       toString(sp.duration_ns), sp.status_code, sp.kind, ((toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) > {p0:Float64} AND toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) <= {p1:Float64})) AS f0
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND sp.trace_id IN {traces:Array(String)} AND ((toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) > {p0:Float64} AND toFloat64OrNull(if(if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')) != '', if(JSONType(sp.attrs, 'ratio') = 'String', JSONExtractString(sp.attrs, 'ratio'), JSONExtractRaw(sp.attrs, 'ratio')), if(JSONType(sp.resource_attrs, 'ratio') = 'String', JSONExtractString(sp.resource_attrs, 'ratio'), JSONExtractRaw(sp.resource_attrs, 'ratio')))) <= {p1:Float64}) OR sp.parent_span_id = '')
ORDER BY sp.trace_id, sp.start_ns, sp.span_id LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = 0.5
-- p1 = 1.25
-- rows = 1001
-- to = 1793534400000
-- traces = ["5b8efff798038103d269b633813fc60c"]

