SELECT v FROM (
  SELECT DISTINCT if(json_extract_string(attrs, '$."order_id"') != '', json_extract_string(attrs, '$."order_id"'), if(json_extract_string(attrs, '$."order.id"') != '', json_extract_string(attrs, '$."order.id"'), if(json_extract_string(resource_attrs, '$."order_id"') != '', json_extract_string(resource_attrs, '$."order_id"'), json_extract_string(resource_attrs, '$."order.id"')))) AS v
  FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND service_name = {p0:String}
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- to = 1793534400000

