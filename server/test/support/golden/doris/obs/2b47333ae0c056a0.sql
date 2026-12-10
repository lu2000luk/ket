SELECT trace_id, s, e, root_service, root_name, spans FROM (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64})) AND trace_id IN {traces:Array(String)}
  GROUP BY trace_id
) AS t

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- to = 1793534400000
-- traces = ["5b8efff798038103d269b633813fc60c"]

