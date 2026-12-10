SELECT name, count() AS n, quantile(0.75)(v) AS p75, countIf(v <= multiIf(name = 'web_vital.lcp', 2500, name = 'web_vital.inp', 200, name = 'web_vital.cls', 0.1, name = 'web_vital.fcp', 1800, name = 'web_vital.ttfb', 800, 0)) AS good,
       countIf(v > multiIf(name = 'web_vital.lcp', 4000, name = 'web_vital.inp', 500, name = 'web_vital.cls', 0.25, name = 'web_vital.fcp', 3000, name = 'web_vital.ttfb', 1800, 0)) AS poor
FROM (
  SELECT name, toFloat64OrNull(if(JSONType(attrs, 'web_vital.value') = 'String', JSONExtractString(attrs, 'web_vital.value'), JSONExtractRaw(attrs, 'web_vital.value'))) AS v FROM ket.otel_spans
  WHERE env_id = {env:UUID} AND name IN ('web_vital.lcp', 'web_vital.inp', 'web_vital.cls', 'web_vital.fcp', 'web_vital.ttfb') AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC') AND ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC') AND if(JSONType(attrs, 'url.path') = 'String', JSONExtractString(attrs, 'url.path'), JSONExtractRaw(attrs, 'url.path')) = {page:String} AND if(JSONType(attrs, 'device.type') = 'String', JSONExtractString(attrs, 'device.type'), JSONExtractRaw(attrs, 'device.type')) = {device:String} AND if(JSONType(attrs, 'geo.country.iso_code') = 'String', JSONExtractString(attrs, 'geo.country.iso_code'), JSONExtractRaw(attrs, 'geo.country.iso_code')) = {country:String}
) AS x
WHERE v IS NOT NULL
GROUP BY name

-- country = "DE"
-- device = "mobile"
-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- page = "/pricing"
-- to = 1793534400000

