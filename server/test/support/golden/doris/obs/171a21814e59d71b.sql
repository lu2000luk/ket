SELECT DISTINCT k FROM (
  SELECT k FROM ket.otel_spans
   LATERAL VIEW explode(json_keys(resource_attrs)) _ket_lv1 AS k WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64})
    AND ts < from_millisecond({to:Int64}) AND size(resource_attrs) > 2
) AS x
ORDER BY k LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

