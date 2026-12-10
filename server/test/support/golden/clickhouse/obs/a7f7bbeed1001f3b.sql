SELECT intDiv(toUnixTimestamp64Milli(sp.ts) - {from:Int64}, {step:Int64}) * {step:Int64} + {from:Int64} AS b, sp.name AS g0,
       max(toFloat64OrNull(if(JSONType(sp.attrs, 'http.response.status_code') = 'String', JSONExtractString(sp.attrs, 'http.response.status_code'), JSONExtractRaw(sp.attrs, 'http.response.status_code')))) AS n
FROM ket.otel_spans AS sp
WHERE sp.env_id = {env:UUID} AND sp.ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND sp.ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')
GROUP BY b, g0
ORDER BY b LIMIT {rows:UInt32}

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- rows = 50001
-- step = 60000
-- to = 1793534400000

