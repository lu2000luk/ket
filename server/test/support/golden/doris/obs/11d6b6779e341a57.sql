SELECT v FROM (
  SELECT DISTINCT json_extract_string(sp.attrs, '$."http.request.method"') AS v
  FROM ket.otel_spans AS sp
  WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64})
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

