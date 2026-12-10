SELECT v FROM (
  SELECT DISTINCT t.root_name AS v
  FROM ket.otel_spans AS sp LEFT JOIN (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64}))
  GROUP BY trace_id
) AS t ON t.trace_id = sp.trace_id
  WHERE sp.env_id = {env:UUID} AND sp.ts >= from_millisecond({from:Int64}) AND sp.ts < from_millisecond({to:Int64})
) AS x
WHERE v != ''
ORDER BY v LIMIT 1000

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000

