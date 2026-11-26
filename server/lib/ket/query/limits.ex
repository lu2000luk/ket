defmodule Ket.Query.Limits do
  @moduledoc """
  Query limits (02 §10.5, 01 §6.2). They protect the server from expensive queries, not envs from each other.

  Compile-time caps (`max_*`) reject a query before it reaches ClickHouse; `settings/1` are the ClickHouse
  limits every statement carries (`readonly = 2` is also on the ClickHouse read pool).
  """

  @defaults %{
    max_range_days: 1100,
    max_series: 10,
    max_breakdown: 25,
    default_breakdown: 10,
    max_buckets: 10_000,
    max_result_rows: 50_000,
    max_filters: 20,
    max_list_values: 1000,
    max_regex_bytes: 256,
    max_value_bytes: 1024,
    max_execution_time: 30,
    max_memory_usage: 2_000_000_000,
    max_bytes_before_external_group_by: 1_000_000_000,
    max_bytes_before_external_sort: 1_000_000_000,
    max_rows_to_read: 5_000_000_000,
    # automatic sampling (02 §10.4): estimated rows above this read SAMPLE 0.1
    sampling_threshold: 100_000_000,
    # statements running at once (02 §10.5): per env, per node; a caller waits this long, then 429
    max_env_concurrency: 4,
    max_node_concurrency: 8,
    queue_wait_ms: 2000
  }

  def defaults, do: @defaults

  @doc "ClickHouse settings for one statement; `comment` is the `log_comment` (JSON: env_id, op, request_id)."
  @spec settings(map, String.t()) :: keyword
  def settings(limits, comment) do
    [
      readonly: 2,
      max_execution_time: limits.max_execution_time,
      max_memory_usage: limits.max_memory_usage,
      max_bytes_before_external_group_by: limits.max_bytes_before_external_group_by,
      max_bytes_before_external_sort: limits.max_bytes_before_external_sort,
      max_rows_to_read: limits.max_rows_to_read,
      max_result_rows: limits.max_result_rows,
      result_overflow_mode: "throw",
      max_threads: 0,
      use_query_cache: 0,
      json_type_escape_dots_in_keys: 1,
      log_comment: comment
    ]
  end
end
