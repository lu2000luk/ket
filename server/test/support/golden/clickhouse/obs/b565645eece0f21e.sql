SELECT v FROM (
  SELECT DISTINCT multiIf(severity_number BETWEEN 1 AND 4, 'trace', severity_number BETWEEN 5 AND 8, 'debug', severity_number BETWEEN 9 AND 12, 'info', severity_number BETWEEN 13 AND 16, 'warn', severity_number BETWEEN 17 AND 20, 'error', severity_number BETWEEN 21 AND 24, 'fatal', severity_text = '', 'unspecified', lowerUTF8(severity_text)) AS v
  FROM ket.otel_logs
  WHERE env_id = {env:UUID} AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND service_name = {p0:String}
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- p0 = "checkout"
-- to = 1793534400000

