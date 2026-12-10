SELECT v FROM (
  SELECT DISTINCT CASE WHEN json_extract_string(attrs, '$."order_id"') != '' THEN json_extract_string(attrs, '$."order_id"') ELSE CASE WHEN json_extract_string(attrs, '$."order.id"') != '' THEN json_extract_string(attrs, '$."order.id"') ELSE CASE WHEN json_extract_string(resource_attrs, '$."order_id"') != '' THEN json_extract_string(resource_attrs, '$."order_id"') ELSE json_extract_string(resource_attrs, '$."order.id"') END END END AS v
  FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String}
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- to = 1793534400000

