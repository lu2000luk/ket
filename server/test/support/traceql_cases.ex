defmodule Ket.Test.TraceQLCases do
  @moduledoc false
  # the TraceQL subset of 21 §5.3.2: one query per supported construct (the parser and golden tests share it)
  use Boundary, check: [in: false, out: false]

  def search do
    [
      "{}",
      "{ true }",
      ~s({ name = "POST /cart/checkout" }),
      ~s({ name != "x" && status = error }),
      ~s({ status = ok || kind = server }),
      ~s'{ !(kind = client) }',
      ~s'{ (status = error || kind = client) && duration > 100ms }',
      ~s({ statusMessage =~ "card.*" }),
      ~s({ name !~ "GET .*" }),
      "{ duration >= 1.5s && duration < 2m }",
      ~s({ span:name = "a" && span:kind = server && span:status = unset && span:duration <= 10us }),
      ~s({ span:id = "a5cc4bd4e5d2bbd4" }),
      ~s({ trace:id = "5b8efff798038103d269b633813fc60c" }),
      ~s({ span:parentID = "a5cc4bd4e5d2bbd4" }),
      ~s({ rootName = "POST /cart/checkout" && rootServiceName = "checkout" }),
      ~s({ trace:rootName = "a" && trace:rootService = "b" && trace:duration > 1s }),
      "{ traceDuration > 200ms }",
      ~s({ span.http.request.method = "POST" }),
      "{ span.http.response.status_code >= 200 && span.http.response.status_code < 300 }",
      "{ .ratio > 0.5 && .ratio <= 1.25 }",
      "{ .cached = true }",
      "{ .elapsed > 20ms }",
      ~s({ resource.service.name = "checkout" }),
      ~s({ .service.name = "checkout" }),
      ~s({ resource.deployment.environment != "dev" }),
      "{ span.enduser.id != nil }",
      ~s({ kind = server } && { kind = client }),
      ~s({ kind = server } || { status = error }),
      ~s({ kind = server } > { kind = client }),
      ~s({ kind = server } >> { name = "render receipt" }),
      ~s({ kind = client } < { kind = server }),
      ~s({ name = "render receipt" } << { kind = server }),
      ~s({ kind = client } ~ { kind = internal }),
      ~s'({ kind = server } > { kind = client }) && { status = error }',
      "{ } | count() > 2",
      "{ kind = server } | avg(duration) > 100ms",
      "{ } | min(duration) >= 1ms",
      "{ } | max(span.http.response.status_code) = 200",
      "{ } | sum(duration) < 10s",
      ~s'{ status = error } | select(span.http.request.method, resource.service.name)',
      "{ } | by(resource.service.name) | count() > 1",
      "{ } | by(name) | avg(duration) > 1ms | select(status)",
      "{ } | { kind = server }"
    ]
  end

  def metrics do
    [
      "{ } | rate()",
      "{ status = error } | rate() by (resource.service.name)",
      "{ } | count_over_time() by (name, kind)",
      "{ } | quantile_over_time(duration, .5, .9, .99)",
      "{ } | quantile_over_time(duration, .95) by (resource.service.name)",
      "{ } | histogram_over_time(duration)",
      "{ } | histogram_over_time(duration) by (span.http.request.method)",
      "{ } | min_over_time(duration)",
      "{ } | max_over_time(span.http.response.status_code) by (name)",
      "{ } | avg_over_time(duration)",
      "{ } | sum_over_time(duration)"
    ]
  end

  # {query, the construct `details.unsupported` names}
  def unsupported do
    [
      {"{ } >> { } >> { }", ">> >>"},
      {"{ } << { } << { }", "<< <<"},
      {"{ } ~ { } ~ { }", "~ ~"},
      {"{ } &>> { }", "&>>"},
      {"{ } &> { }", "&>"},
      {"{ } &<< { }", "&<<"},
      {"{ } &~ { }", "&~"},
      {"{ } !> { }", "!>"},
      {~s({ event:name = "exception" }), "event:"},
      {~s({ event.exception.message = "x" }), "event."},
      {~s({ link:spanID = "x" }), "link:"},
      {~s({ link.foo = "x" }), "link."},
      {~s({ instrumentation:name = "x" }), "instrumentation:"},
      {~s({ .tags = ["a", "b"] }), "["},
      {"{ span.enduser.id = nil }", "= nil"},
      {~s'{ } | coalesce()', "coalesce"},
      {"{ } | compare({ status = error })", "compare"},
      {"{ } | rate() | topk(5)", "|"},
      {"{ } | rate() with (exemplars=true)", "with"}
    ]
  end
end
