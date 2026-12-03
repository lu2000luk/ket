SELECT floor(log2(greatest(e - s, 1))) AS b, count(*) AS n FROM (
  SELECT trace_id, cast(unix_timestamp(min(start_ts)) * 1000 AS BIGINT) AS s, cast(unix_timestamp(max(end_ts)) * 1000 AS BIGINT) AS e,
         min_by_merge(root_service) AS root_service, min_by_merge(root_name) AS root_name,
         sum(span_count) AS spans, sum(error_count) AS errors, cast(max(user_id) AS STRING) AS u, coalesce(sum(CASE WHEN user_id = {user:UUID} THEN 1 ELSE 0 END), 0) AS mine
  FROM ket.otel_traces
  WHERE env_id = {env:UUID} AND day >= to_date(from_millisecond({from:Int64}))
    AND day <= to_date(from_millisecond({to:Int64}))
  GROUP BY trace_id
) AS t
WHERE s >= {from:Int64} AND s < {to:Int64} AND root_service = {service:String} AND locate(lower({q:String}), lower(root_name)) > 0 AND e - s >= {min_d:Int64} AND e - s <= {max_d:Int64} AND errors > 0 AND mine > 0 AND trace_id = {trace:String}
GROUP BY b

-- env = "00000000-0000-0000-0000-000000000001"
-- from = 1793527200000
-- max_d = 5000
-- min_d = 10
-- q = "cart"
-- service = "checkout"
-- to = 1793534400000
-- trace = "5b8efff798038103d269b633813fc60c"
-- user = "0193f1c2-0000-7000-8000-000000000001"

