-- SQL editor (02 §10.7.4 item 6): the settings profile of every ket_sql_<env> user. Applied by Ket.Query.SQL.Users as
-- the Ket admin user, idempotent. MAX/CONST constraints, so a SETTINGS clause or an HTTP parameter cannot raise them.
-- Added to the plan's list: max_result_bytes, max_bytes_before_external_sort, a per-user concurrency backstop
-- (the Elixir slots are per node), use_query_cache = 0 (spike S3 risk 4) and cancel-on-disconnect, so a query Ket
-- stops waiting for stops running.
CREATE SETTINGS PROFILE IF NOT EXISTS ket_sql {on_cluster};
ALTER SETTINGS PROFILE ket_sql {on_cluster} SETTINGS
  readonly = 2 CONST,
  max_execution_time = 60 MAX 60,
  max_result_rows = 100000 MAX 100000,
  max_result_bytes = 67108864 MAX 67108864,
  max_memory_usage = 2000000000 MAX 2000000000,
  max_bytes_before_external_group_by = 1000000000 MAX 1000000000,
  max_bytes_before_external_sort = 1000000000 MAX 1000000000,
  max_rows_to_read = 5000000000 MAX 5000000000,
  max_concurrent_queries_for_user = 8 MAX 8,
  use_query_cache = 0 CONST,
  cancel_http_readonly_queries_on_client_close = 1 CONST;

-- ad-hoc exports (02 §12.2): the same view access through ket_sqlx_<env>, with the export caps (10M rows, 30 min)
CREATE SETTINGS PROFILE IF NOT EXISTS ket_sql_export {on_cluster};
ALTER SETTINGS PROFILE ket_sql_export {on_cluster} SETTINGS
  readonly = 2 CONST,
  max_execution_time = 1800 MAX 1800,
  max_result_rows = 10000000 MAX 10000000,
  max_result_bytes = 10737418240 MAX 10737418240,
  max_memory_usage = 2000000000 MAX 2000000000,
  max_bytes_before_external_group_by = 1000000000 MAX 1000000000,
  max_bytes_before_external_sort = 1000000000 MAX 1000000000,
  max_rows_to_read = 5000000000 MAX 5000000000,
  max_concurrent_queries_for_user = 2 MAX 2,
  use_query_cache = 0 CONST,
  cancel_http_readonly_queries_on_client_close = 1 CONST;
