SELECT name, count(*) AS n, percentile_approx(v, 0.75) AS p75, coalesce(sum(CASE WHEN v <= CASE WHEN name = 'web_vital.lcp' THEN 2500 WHEN name = 'web_vital.inp' THEN 200 WHEN name = 'web_vital.cls' THEN 0.1 WHEN name = 'web_vital.fcp' THEN 1800 WHEN name = 'web_vital.ttfb' THEN 800 ELSE 0 END THEN 1 ELSE 0 END), 0) AS good,
       coalesce(sum(CASE WHEN v > CASE WHEN name = 'web_vital.lcp' THEN 4000 WHEN name = 'web_vital.inp' THEN 500 WHEN name = 'web_vital.cls' THEN 0.25 WHEN name = 'web_vital.fcp' THEN 3000 WHEN name = 'web_vital.ttfb' THEN 1800 ELSE 0 END THEN 1 ELSE 0 END), 0) AS poor
FROM (
  SELECT name, cast(json_extract_string(attrs, '$."web_vital.value"') AS DOUBLE) AS v FROM ket.otel_spans
  WHERE env_id = {env:UUID} AND name IN ('web_vital.lcp', 'web_vital.inp', 'web_vital.cls', 'web_vital.fcp', 'web_vital.ttfb') AND ts >= from_millisecond({from:Int64}) AND ts < from_millisecond({to:Int64}) AND json_extract_string(attrs, '$."url.path"') = {page:String} AND json_extract_string(attrs, '$."device.type"') = {device:String} AND json_extract_string(attrs, '$."geo.country.iso_code"') = {country:String}
) AS x
WHERE v IS NOT NULL
GROUP BY name

-- country = "DE"
-- device = "mobile"
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- page = "/pricing"
-- to = 1793534400000

