defmodule Ket.Integrations.ObsGoldenTest do
  # #397 (21 §4.2, §4.5, 11 §8): the export wire of every first observability kind against Ket.Test.FakeObs, pinned
  # in test/support/golden/wire/obs (OTLP/JSON for jaeger, tempo, loki and prometheus, Zipkin v2 JSON, the Loki
  # push API, Prometheus remote write 1.0 as its uncompressed protobuf), and Ket.Otel.Import's anti-join statements
  # per analytics dialect in test/support/golden/<dialect>/otel_import (Doris has no server in the tests, R-25).
  # KET_GOLDEN_UPDATE=1 rewrites them.
  use ExUnit.Case, async: false
  @moduletag :golden

  alias Ket.Analytics
  alias Ket.Analytics.Dialect
  alias Ket.Analytics.Doris.Compat
  alias Ket.Integrations.{Kinds, Obs}
  alias Ket.Integrations.Obs.{Otlp, Wire}
  alias Ket.Otel.Import
  alias Ket.Test.{ConnectorsFixture, FakeObs, Golden}

  @t 1_793_491_200_000

  @spans [
    %{
      "trace_id" => "5b8efff798038103d269b633813fc60c",
      "span_id" => "eee19b7ec3c1b174",
      "parent_span_id" => nil,
      "name" => "GET /items",
      "kind" => 2,
      "status_code" => 2,
      "status_message" => "boom",
      "service" => "checkout",
      "start_ns" => @t * 1_000_000,
      "end_ns" => (@t + 250) * 1_000_000,
      "attributes" => %{"http.route" => "/items", "http.status_code" => 500},
      "resource" => %{"deployment.environment" => "prod"},
      "events" => [%{"time_ns" => (@t + 10) * 1_000_000, "name" => "retry", "attributes" => %{}}]
    },
    %{
      "trace_id" => "5b8efff798038103d269b633813fc60c",
      "span_id" => "eee19b7ec3c1b175",
      "parent_span_id" => "eee19b7ec3c1b174",
      "name" => "SELECT items",
      "kind" => 3,
      "status_code" => 0,
      "status_message" => "",
      "service" => "checkout",
      "start_ns" => (@t + 5) * 1_000_000,
      "end_ns" => (@t + 105) * 1_000_000,
      "attributes" => %{"db.system" => "postgresql"},
      "resource" => %{"deployment.environment" => "prod"},
      "events" => []
    }
  ]

  @logs [
    %{
      "time_ns" => @t * 1_000_000 + 7,
      "service" => "checkout",
      "severity_number" => 17,
      "severity_text" => "error",
      "body" => "payment declined",
      "trace_id" => "5b8efff798038103d269b633813fc60c",
      "span_id" => "eee19b7ec3c1b174",
      "attributes" => %{"order" => "o-1"},
      "resource" => %{}
    }
  ]

  @points [
    %{
      "name" => "checkout.orders",
      "service" => "checkout",
      "labels" => %{"region" => "eu"},
      "unit" => "1",
      "ts_ms" => @t,
      "value" => 3.0
    },
    %{
      "name" => "checkout.orders",
      "service" => "checkout",
      "labels" => %{"region" => "eu"},
      "unit" => "1",
      "ts_ms" => @t + 60_000,
      "value" => 5.0
    },
    %{
      "name" => "checkout.orders",
      "service" => "checkout",
      "labels" => %{"region" => "us"},
      "unit" => "1",
      "ts_ms" => @t,
      "value" => 1.0
    }
  ]

  setup do
    on_exit(ConnectorsFixture.allow_hosts())
    f = FakeObs.start()
    on_exit(fn -> FakeObs.stop(f) end)
    %{f: f}
  end

  defp export(f, kind, signal, items, config \\ %{}) do
    {:ok, mod} = Kinds.fetch(kind)

    inst = %{
      id: "int_01h455vb4pex5vsknk084sn02q",
      name: kind,
      kind: kind,
      config: Map.merge(%{"base_url" => f.url, "tenant" => "team-a"}, config),
      credentials: %{"bearer_token" => "tok"}
    }

    assert :ok = Obs.post(mod, inst, signal, Otlp.request(signal, items))
    [post] = FakeObs.posts(f)
    assert post.headers["authorization"] == "Bearer tok"
    assert post.headers["x-scope-orgid"] == "team-a"
    post
  end

  defp golden_json(name, post) do
    text = post.path <> "\n" <> post.headers["content-type"] <> "\n" <> pretty(post.body)
    Golden.text!("wire", "obs", name, text)
  end

  defp pretty(body), do: body |> Jason.decode!() |> Jason.encode!(pretty: true) |> Kernel.<>("\n")

  test "traces: OTLP/JSON to jaeger and tempo, Zipkin v2 to zipkin", %{f: f} do
    golden_json("jaeger_traces.json", export(f, "jaeger", "traces", @spans))
  end

  test "tempo traces are OTLP/JSON", %{f: f} do
    golden_json("tempo_traces.json", export(f, "tempo", "traces", @spans))
  end

  test "zipkin traces are Zipkin v2 JSON", %{f: f} do
    post = export(f, "zipkin", "traces", @spans)
    assert post.path == "/api/v2/spans"
    golden_json("zipkin_traces.json", post)
    # what Ket reads back is what it sent
    back = post.body |> Jason.decode!() |> Wire.from_zipkin()

    assert Enum.map(back, &{&1["span_id"], &1["parent_span_id"], &1["status_code"]}) ==
             [{"eee19b7ec3c1b174", nil, 2}, {"eee19b7ec3c1b175", "eee19b7ec3c1b174", 0}]
  end

  test "loki logs: OTLP under /otlp, or the push API", %{f: f} do
    post = export(f, "loki", "logs", @logs)
    assert post.path == "/otlp/v1/logs"
    golden_json("loki_logs_otlp.json", post)
  end

  test "loki push API", %{f: f} do
    post = export(f, "loki", "logs", @logs, %{"export_api" => "push"})
    assert post.path == "/loki/api/v1/push"
    golden_json("loki_logs_push.json", post)
  end

  test "prometheus remote write 1.0: snappy protobuf, and OTLP metrics", %{f: f} do
    post = export(f, "prometheus", "metrics", @points)
    assert post.path == "/api/v1/write"
    assert post.headers["content-encoding"] == "snappy"
    assert post.headers["x-prometheus-remote-write-version"] == "0.1.0"
    raw = Wire.unsnappy(post.body)
    assert raw == Wire.write_request(@points)

    Golden.text!(
      "wire",
      "obs",
      "prometheus_remote_write.hex",
      Base.encode16(raw, case: :lower) <> "\n"
    )
  end

  test "prometheus OTLP metrics", %{f: f} do
    post = export(f, "prometheus", "metrics", @points, %{"export_api" => "otlp"})
    assert post.path == "/api/v1/otlp/v1/metrics"
    golden_json("prometheus_metrics_otlp.json", post)
  end

  test "a signal outside the export matrix is not sent", %{f: f} do
    {:ok, mod} = Kinds.fetch("jaeger")
    inst = %{id: "int_x", kind: "jaeger", config: %{"base_url" => f.url}, credentials: %{}}
    assert :ok = Obs.post(mod, inst, "logs", Otlp.request("logs", @logs))
    assert FakeObs.posts(f) == []
  end

  describe "anti-join statements" do
    @ids {{"00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"}, "ket"}

    defp check(name, fun) do
      Golden.check!("otel_import", name, fn -> [fun.()] end)

      sql =
        Analytics.with_backend(:doris, fn -> Dialect.rewrite(Analytics.dialect(), fun.().sql) end)

      assert Compat.unsupported(IO.iodata_to_binary(sql)) == [],
             "#{inspect(name)}: no Doris equivalent"
    end

    test "spans, log records and points" do
      span =
        {:otel_span,
         %{ts: @t, trace_id: "5b8efff798038103d269b633813fc60c", span_id: "eee19b7ec3c1b174"}}

      log = {:otel_log, %{ts: @t, time_ns: @t * 1_000_000}}
      point = {:otel_metric, %{ts: @t, name: "checkout.orders", series_hash: 7}}

      check(:traces, fn -> Import.statement("traces", @ids, [span]) end)
      check(:logs, fn -> Import.statement("logs", @ids, [log]) end)
      check(:metrics, fn -> Import.statement("metrics", @ids, [point]) end)
    end
  end
end
