defmodule Ket.Test.LogQLCases do
  @moduledoc false
  # the LogQL subset of 21 §5.3.3: one query per supported construct, and the refused ones (the parser and golden
  # tests share them)
  use Boundary, check: [in: false, out: false]

  def logs do
    [
      ~s({service_name="checkout"}),
      ~s({service_name="checkout", level!="debug"}),
      ~s({service_name=~"check.*"}),
      ~s({service_name!~"cart|search", level="error"}),
      ~s({level="error"} |= "timeout"),
      ~s({level="error"} != "health"),
      ~s<{level="error"} |~ "time(d)? ?out">,
      ~s({level="error"} !~ "^GET"),
      ~s({level="error"} |= "card" or "payment"),
      ~s({level="error"} |= `quoted "raw"`),
      ~s({service_name="checkout"} | json),
      ~s({service_name="checkout"} | json reason="reason", n="nested.count"),
      ~s({service_name="checkout"} | logfmt),
      ~s({service_name="checkout"} | logfmt --strict --keep-empty),
      ~s({service_name="checkout"} | level="error"),
      ~s({service_name="checkout"} | order_id="1234"),
      ~s({service_name="checkout"} | severity_number >= 17),
      ~s({service_name="checkout"} | json | attempt > 2),
      ~s({service_name="checkout"} | logfmt | took > 250ms),
      ~s({service_name="checkout"} | json | size >= 1KB),
      ~s({service_name="checkout"} | level="error" and order_id!="1"),
      ~s({service_name="checkout"} | level="error" or level="warn"),
      ~s<{service_name="checkout"} | (level="error" or level="warn") and order_id=~"12.*">,
      ~s({service_name="checkout"} | line_format "{{.level}}: {{.order_id}}"),
      ~s({service_name="checkout"} | label_format svc=service_name, lvl="{{.level}}"),
      ~s({service_name="checkout"} | drop trace_id, order_id),
      ~s({service_name="checkout"} | keep level, service_name),
      ~s({service_name="checkout"} | json | __error__=""),
      ~s({order_id="1234"}),
      ~s({deployment_environment="production"}),
      ~s({trace_id="5b8efff798038103d269b633813fc60c"}),
      ~s({event_name="payment.declined"}),
      ~s({__ket__="events"}),
      ~s({__ket__="events", event="$pageview"}),
      ~s({__ket__="events", source="web"} |= "pricing"),
      ~s({__ket__="events"} | json | properties_plan="pro"),
      ~s({__ket__="requests"}),
      ~s({__ket__="requests", status="500", method="POST"}),
      ~s({__ket__="requests", type="ai"} | json | duration_ms > 1000)
    ]
  end

  def metrics do
    [
      ~s'count_over_time({service_name="checkout"}[5m])',
      ~s'rate({service_name="checkout"}[1m])',
      ~s'bytes_over_time({service_name="checkout"}[5m])',
      ~s'bytes_rate({service_name="checkout"}[5m])',
      ~s'sum by (level) (count_over_time({service_name="checkout"}[5m]))',
      ~s'sum without (trace_id) (rate({service_name="checkout"} |= "error" [5m]))',
      ~s'count_over_time({service_name="checkout"} | json | attempt > 1 [5m])',
      ~s'sum_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'avg_over_time({service_name="checkout"} | logfmt | unwrap duration(took) [5m]) by (level)',
      ~s'max_over_time({service_name="checkout"} | json | unwrap bytes(size) [5m])',
      ~s'quantile_over_time(0.99, {service_name="checkout"} | json | unwrap attempt [5m]) by (service_name)',
      ~s'min_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'first_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'last_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'stddev_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'stdvar_over_time({service_name="checkout"} | json | unwrap attempt [5m])',
      ~s'avg(rate({service_name="checkout"}[5m]))',
      ~s'min by (level) (count_over_time({service_name="checkout"}[5m]))',
      ~s'max(count_over_time({service_name="checkout"}[5m]))',
      ~s'count(count_over_time({service_name="checkout"}[5m]))',
      ~s'stddev(count_over_time({service_name="checkout"}[5m]))',
      ~s'stdvar(count_over_time({service_name="checkout"}[5m]))',
      ~s'topk(3, sum by (service_name) (rate({level="error"}[5m])))',
      ~s'bottomk(2, count_over_time({level="error"}[5m]))',
      ~s'sum(rate({service_name="checkout"}[5m])) * 60',
      ~s'count_over_time({service_name="checkout"}[5m]) > 5',
      ~s'count_over_time({service_name="checkout"}[5m]) >= bool 2',
      ~s'sum by (event) (count_over_time({__ket__="events"}[1h]))',
      ~s'sum by (status) (rate({__ket__="requests"}[5m]))',
      ~s'avg_over_time({__ket__="requests"} | json | unwrap duration_ms [5m]) by (route)'
    ]
  end

  # refused with invalid_input and details.unsupported (or a parse error naming the construct)
  def unsupported do
    [
      ~s({service_name="checkout"} | pattern "<_> <status>"),
      ~s[{service_name="checkout"} | regexp "(?P<s>\\d+)"],
      ~s({service_name="checkout"} | unpack),
      ~s({service_name="checkout"} | decolorize),
      ~s({service_name="checkout"} | distinct level),
      ~s({service_name="checkout"} |> "<_> error"),
      ~s<{service_name="checkout"} |= ip("10.0.0.1")>,
      ~s<{service_name="checkout"} | addr = ip("10.0.0.0/8")>,
      ~s'absent_over_time({service_name="checkout"}[5m])',
      ~s'rate_counter({service_name="checkout"} | json | unwrap n [5m])',
      ~s'sort(count_over_time({service_name="checkout"}[5m]))',
      ~s'label_replace(rate({service_name="checkout"}[5m]), "a", "$1", "b", "(.*)")',
      ~s'rate({service_name="a"}[5m]) / rate({service_name="b"}[5m])',
      ~s'rate({service_name="a"}[5m]) or rate({service_name="b"}[5m])',
      ~s'count_over_time({service_name="a"}[5m:1m])',
      ~s'count_over_time({service_name="a"}[5m] offset 1h)',
      ~s({service_name!="checkout"}),
      ~s({}),
      ~s<{service_name="checkout"} |~ "(?=x)">
    ]
  end
end
