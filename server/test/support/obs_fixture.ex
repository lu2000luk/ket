defmodule Ket.Test.ObsFixture do
  @moduledoc """
  The data the observability kind suites (#398, #399) read back through `Ket.Test.FakeObs`: normalized spans, log
  records and Prometheus samples, a bulk of 2500 spans and log lines, and the items of the export goldens. `Sink` sends
  what a run writes to the test process.
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.Integrations.Obs.Otlp

  @min 60_000
  @t 1_793_491_200_000_000_000
  @items %{
    "traces" => [
      %{
        "trace_id" => "5b8efff798038103d269b633813fc60c",
        "span_id" => "eee19b7ec3c1b174",
        "name" => "GET /items",
        "kind" => 2,
        "status_code" => 2,
        "status_message" => "boom",
        "service" => "checkout",
        "start_ns" => @t,
        "end_ns" => @t + 250_000_000,
        "attributes" => %{"http.route" => "/items"}
      }
    ],
    "logs" => [
      %{
        "time_ns" => @t,
        "service" => "checkout",
        "severity_number" => 17,
        "severity_text" => "error",
        "body" => "payment declined",
        "attributes" => %{"order" => "o-1"}
      }
    ],
    "metrics" => [
      %{
        "name" => "checkout.orders",
        "service" => "checkout",
        "labels" => %{"region" => "eu"},
        "unit" => "1",
        "ts_ms" => div(@t, 1_000_000),
        "value" => 3.0
      }
    ]
  }

  defmodule Sink do
    @moduledoc false
    def write(_inst, _env_id, sig, req, token) do
      items =
        case sig do
          "traces" -> Otlp.spans(req)
          "logs" -> Otlp.logs(req)
          "metrics" -> Otlp.points(req)
        end

      send(self(), {:page, sig, token, items})
      {:ok, %{"read" => length(items), "written" => length(items)}}
    end
  end

  # 12 traces (web → api, one every 10 min, the newest 30 s old; trace 4 failed and took 2 s), a log line per trace, a
  # counter sample a minute for 3 hours
  def data(now) do
    spans =
      for t <- 1..12, start = now - 30_000 - (t - 1) * 10 * @min do
        status = if t == 4, do: 2, else: 0
        took = if t == 4, do: 2000, else: 20

        [
          span(t, t * 2, nil, "web", "GET /items", start, {status, took}),
          span(t, t * 2 + 1, t * 2, "api", "SELECT items", start + 5, {0, 10})
        ]
      end

    logs =
      for t <- 1..12 do
        log(
          now - 15_000 - (t - 1) * 10 * @min,
          if(t == 7, do: ~S(it's 100% \ done), else: "served items #{t}"),
          if(t == 4, do: {"error", 17}, else: {"info", 9}),
          hex(t, 32)
        )
      end

    samples =
      for m <- 0..180, code <- ["200", "500"] do
        %{
          "name" => "http_requests_total",
          "labels" => %{"job" => "api", "code" => code},
          "ts_ms" => now - m * @min,
          "value" => (180 - m) * if(code == "200", do: 10, else: 1)
        }
      end

    %{spans: List.flatten(spans), logs: logs, samples: samples}
  end

  # 2500 spans and log lines of service `bulk` within 25 s, two per time
  def bulk(at) do
    spans =
      for n <- 1..2500,
          do: span(1000 + n, 100_000 + n, nil, "bulk", "tick", at + 20 * div(n, 2), {0, 1})

    logs =
      for n <- 1..2500,
          do: log(at + 20 * div(n, 2), "tick #{n}", {"info", 9}, hex(1000 + n, 32), "bulk")

    %{spans: spans, logs: logs, samples: []}
  end

  def span(t, s, parent, svc, name, start_ms, {status, took}) do
    %{
      "trace_id" => hex(t, 32),
      "span_id" => hex(s, 16),
      "parent_span_id" => parent && hex(parent, 16),
      "name" => name,
      "kind" => 2,
      "status_code" => status,
      "status_message" => if(status == 2, do: "boom", else: ""),
      "service" => svc,
      "start_ns" => start_ms * 1_000_000 + 123_000,
      "end_ns" => (start_ms + took) * 1_000_000 + 123_000,
      "attributes" => %{"http.route" => "/items"},
      "resource" => %{"deployment.environment" => "prod"},
      "events" => []
    }
  end

  def log(ms, body, {text, number}, trace_id, service \\ "web"),
    do: %{
      "time_ns" => ms * 1_000_000,
      "service" => service,
      "severity_text" => text,
      "severity_number" => number,
      "body" => body,
      "trace_id" => trace_id,
      "span_id" => nil,
      "attributes" => %{"http.route" => "/items"},
      "resource" => %{}
    }

  def hex(n, w),
    do: n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(w, "0")

  def export_items(signal), do: @items[signal]
end
