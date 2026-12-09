defmodule Ket.Test.PromQLCases do
  @moduledoc false
  # the PromQL subset of 21 §5.3.4: one query per supported construct (the parser and golden tests share it)
  use Boundary, check: [in: false, out: false]

  def supported do
    [
      # selectors: the four matchers, offset, @
      "http_server_requests_total",
      ~s(http_server_requests_total{http_route="/cart"}),
      ~s(http_server_requests_total{http_route!="/cart", job=~"check.*"}),
      ~s({__name__=~"http_server_.*", http_route!~"/log.*"}),
      ~s({"http_server_requests_total", cpu=""}),
      "http_server_requests_total offset 5m",
      "http_server_requests_total offset -1m",
      "http_server_requests_total @ 1793491200",
      "http_server_requests_total @ end()",
      "http_server_requests_total[5m]",
      "http_server_requests_total[1h] offset 1d",
      "http_server_requests_total[5m] @ start()",
      # range functions
      "rate(http_server_requests_total[5m])",
      "irate(http_server_requests_total[5m])",
      "increase(http_server_requests_total[1h])",
      "delta(process_cpu_utilization_ratio[10m])",
      "idelta(process_cpu_utilization_ratio[10m])",
      "resets(http_server_requests_total[1h])",
      "changes(process_cpu_utilization_ratio[1h])",
      "deriv(process_cpu_utilization_ratio[10m])",
      "avg_over_time(process_cpu_utilization_ratio[10m])",
      "min_over_time(process_cpu_utilization_ratio[10m])",
      "max_over_time(process_cpu_utilization_ratio[10m])",
      "sum_over_time(process_cpu_utilization_ratio[10m])",
      "count_over_time(process_cpu_utilization_ratio[10m])",
      "last_over_time(process_cpu_utilization_ratio[10m])",
      "quantile_over_time(0.9, process_cpu_utilization_ratio[10m])",
      "stddev_over_time(process_cpu_utilization_ratio[10m])",
      # aggregations
      "sum(rate(http_server_requests_total[5m]))",
      "avg by (job) (process_cpu_utilization_ratio)",
      "min without (cpu) (process_cpu_utilization_ratio)",
      "max(process_cpu_utilization_ratio) by (job)",
      "count(http_server_requests_total)",
      "stddev(process_cpu_utilization_ratio)",
      "topk(3, http_server_requests_total)",
      "bottomk(1, http_server_requests_total)",
      "quantile(0.9, process_cpu_utilization_ratio)",
      ~s{count_values("value", process_cpu_utilization_ratio)},
      # binary operators
      "http_server_requests_total * 2",
      "2 + http_server_requests_total",
      "http_server_duration_milliseconds_sum / on(job) http_server_duration_milliseconds_count",
      "http_server_duration_milliseconds_sum / ignoring(le) http_server_duration_milliseconds_count",
      "http_server_requests_total > 10",
      "http_server_requests_total > bool 10",
      "process_cpu_utilization_ratio == bool on(job) process_cpu_utilization_ratio",
      "http_server_requests_total and http_server_requests_total",
      "http_server_requests_total or process_cpu_utilization_ratio",
      "http_server_requests_total unless on(http_route) http_server_requests_total",
      # functions
      "histogram_quantile(0.95, sum by (le) (rate(http_server_duration_milliseconds_bucket[5m])))",
      "histogram_quantile(0.5, rate(queue_latency_seconds_bucket[5m]))",
      "abs(process_cpu_utilization_ratio)",
      "ceil(process_cpu_utilization_ratio)",
      "floor(process_cpu_utilization_ratio)",
      "round(process_cpu_utilization_ratio, 0.5)",
      "clamp(process_cpu_utilization_ratio, 0, 1)",
      "clamp_min(process_cpu_utilization_ratio, 0.1)",
      "clamp_max(process_cpu_utilization_ratio, 0.9)",
      "time()",
      "vector(1)",
      "scalar(sum(http_server_requests_total))",
      ~s{label_join(http_server_requests_total, "dst", "-", "job", "http_route")},
      ~s{label_replace(http_server_requests_total, "route", "$1", "http_route", "/(.*)")},
      "sort(http_server_requests_total)",
      "sort_desc(http_server_requests_total)",
      ~s|absent(nonexistent_metric{job="api"})|,
      "gc_pause_milliseconds{quantile=\"0.99\"}"
    ]
  end

  # {query, the construct `details.unsupported` names}
  def unsupported do
    [
      {"rate(http_server_requests_total[1h:5m])", "subqueries"},
      {"max_over_time(rate(http_server_requests_total[5m])[1h:])", "subqueries"},
      {"predict_linear(process_cpu_utilization_ratio[1h], 3600)", "predict_linear"},
      {"holt_winters(process_cpu_utilization_ratio[1h], 0.5, 0.5)", "holt_winters"},
      {"double_exponential_smoothing(process_cpu_utilization_ratio[1h], 0.5, 0.5)",
       "double_exponential_smoothing"},
      {~s{label_replace(up, "a", "$2", "b", "(.)(.)")}, "label_replace groups beyond $1"},
      {~s|label_replace(up, "a", "${name}", "b", "(?P<name>.)")|,
       "label_replace groups beyond $1"},
      {"http_server_requests_total * on(job) group_left process_cpu_utilization_ratio",
       "group_left"},
      {"http_server_requests_total * on(job) group_right(cpu) process_cpu_utilization_ratio",
       "group_right"},
      {"histogram_count(rate(x[5m]))", "histogram_count"},
      {"histogram_sum(rate(x[5m]))", "histogram_sum"},
      {"histogram_avg(rate(x[5m]))", "histogram_avg"},
      {"histogram_fraction(0, 1, rate(x[5m]))", "histogram_fraction"},
      {"histogram_stddev(rate(x[5m]))", "histogram_stddev"},
      {"histogram_stdvar(rate(x[5m]))", "histogram_stdvar"}
    ]
  end
end
