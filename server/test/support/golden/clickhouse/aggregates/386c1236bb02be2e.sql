SELECT dims, bucket_start, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric = {metric:String} AND dims IN {dims:Array(String)}
GROUP BY dims, bucket_start ORDER BY dims, bucket_start

-- dims = ["{}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, bucket_start, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric = {metric:String} AND dims IN {dims:Array(String)}
GROUP BY dims, bucket_start ORDER BY dims, bucket_start

-- dims = ["{}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metric = "visitors_day"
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, bucket_start, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric = {metric:String} AND dims IN {dims:Array(String)}
GROUP BY dims, bucket_start ORDER BY dims, bucket_start

-- dims = ["{}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metric = "visits_day"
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, metric, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims IN {dims:Array(String)}
GROUP BY dims, metric ORDER BY dims, metric

-- dims = ["{\"goal\":\"Signup\"}"]
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "events_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT metric, sum(value) AS v FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims = '{}'
GROUP BY metric ORDER BY metric

-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day", "duration_s_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"browser\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"channel\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"city\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"country\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"device\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"entry_page\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"exit_page\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"hostname\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"os\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"page\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"region\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"source\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"utm_campaign\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"utm_content\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"utm_medium\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"utm_source\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"

-- next statement
SELECT dims, sum(CASE WHEN metric = 'visitors_day' THEN value ELSE 0 END) AS visitors, sum(CASE WHEN metric = 'visits_day' THEN value ELSE 0 END) AS visits, sum(CASE WHEN metric = 'pageviews_day' THEN value ELSE 0 END) AS pageviews, sum(CASE WHEN metric = 'bounces_day' THEN value ELSE 0 END) AS bounces FROM imported_aggregates FINAL
WHERE env_id = {env:UUID} AND integration_id IN {ids:Array(String)} AND bucket_start >= {from:DateTime64(3)} AND bucket_start < {to:DateTime64(3)} AND metric IN {metrics:Array(String)} AND dims LIKE {dim:String}
GROUP BY dims ORDER BY visitors DESC, visits DESC, dims LIMIT 10

-- dim = "{\"utm_term\":%"
-- env = "01890a5d-ac96-774b-bcce-b302099a8057"
-- from = ~U[2026-04-03 00:00:00.000Z]
-- ids = ["int_a"]
-- metrics = ["visitors_day", "visits_day", "pageviews_day", "bounces_day"]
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
-- setting log_comment = "{\"op\":\"insights.web\",\"request_id\":null,\"env_id\":\"01890a5d-ac96-774b-bcce-b302099a8057\"}"
