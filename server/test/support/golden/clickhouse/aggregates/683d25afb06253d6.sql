SELECT dims, bucket_start, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric = {metric:String} AND dims IN {dims:Array(String)}
GROUP BY dims, bucket_start ORDER BY dims, bucket_start

-- dims = ["{\"goal\":\"Signup\"}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-08 00:00:00.000Z]
-- ids = ["int_a"]
-- metric = "events_day"
-- to = ~U[2026-04-11 00:00:00.000Z]
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, bucket_start, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric = {metric:String} AND dims IN {dims:Array(String)}
GROUP BY dims, bucket_start ORDER BY dims, bucket_start

-- dims = ["{}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-08 00:00:00.000Z]
-- ids = ["int_a"]
-- metric = "pageviews_day"
-- to = ~U[2026-04-11 00:00:00.000Z]
-- setting readonly = 2
-- setting max_execution_time = 30
-- setting max_memory_usage = 2000000000
-- setting max_bytes_before_external_group_by = 1000000000
-- setting max_bytes_before_external_sort = 1000000000
-- setting max_rows_to_read = 5000000000
-- setting max_result_rows = 50000
-- setting result_overflow_mode = "throw"
-- setting max_threads = 0
-- setting use_query_cache = 0
-- setting json_type_escape_dots_in_keys = 1
-- setting log_comment = "{\"op\":\"insights.query\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"
