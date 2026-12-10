defmodule Ket.Traces.ExportWireTest do
  # #401 (21 §5.1): kept request traces leave Ket continuously through every telemetry_sink install whose signals
  # hold request_traces: a fake OTLP collector, a fake Zipkin (Zipkin v2 JSON) and a fake Datadog OTLP intake
  # (dd-api-key) receive them with ket.request_id on every span, ket.link.* with ket.link.url, span links and the
  # resource's service.instance.id and deployment.environment.name; an install without the signal gets nothing.
  # The on-demand files of request_traces.export are pinned per format in test/support/golden/wire/request_traces
  # (KET_GOLDEN_UPDATE=1 rewrites them). The app env and the named exporter are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Integrations.Kinds
  alias Ket.Integrations.Kinds.Otlp, as: OtlpKind
  alias Ket.Integrations.Obs.{Otlp, Wire}
  alias Ket.Ops
  alias Ket.Otel.{Decode, Export}
  alias Ket.Test.{ConnectorsFixture, FakeObs, Golden}
  alias Ket.Traces.Export, as: TraceExport
  alias Ket.Traces.Store

  setup do
    c = ConnectorsFixture.tenancy()
    f = FakeObs.start()
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    Application.put_env(:ket, OtlpKind, allow_hosts: ["127.0.0.1"])
    restore = ConnectorsFixture.allow_hosts()
    Application.put_env(:ket, Export, enabled: false, flush_ms: 3_600_000, sleep: fn _ -> :ok end)
    start_supervised!(Export)

    on_exit(fn ->
      FakeObs.stop(f)
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, OtlpKind)
      Application.delete_env(:ket, Export)
      Application.put_env(:ket, Store, enabled: false)
      restore.()
    end)

    Map.put(c, :f, f)
  end

  defp install(c, kind, name, config, credentials \\ %{}) do
    {:ok, created} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: kind,
        name: name,
        config: config,
        credentials: credentials
      })

    created
  end

  defp kept_trace(c) do
    air = Ket.ID.generate("air")
    rid = Ket.ID.generate("req")

    span = fn id, parent, name, attrs ->
      %{
        id: <<id::64>>,
        parent: parent && <<parent::64>>,
        name: name,
        kind: if(parent, do: :internal, else: :server),
        start: id * 1_000,
        end: 900_000,
        status: :ok,
        message: nil,
        attrs: attrs,
        events: []
      }
    end

    %{
      trace_id: <<9::128>>,
      root_span_id: <<1::64>>,
      parent_span_id: nil,
      tracestate: nil,
      request_id: rid,
      start_unix_ns: System.os_time(:nanosecond),
      duration_ns: 1_000_000,
      ttfb_ns: 500_000,
      response_end_ns: 1_000_000,
      recording: :full,
      env_id: c.env,
      span_count: 2,
      error_count: 0,
      air: air,
      spans: [
        span.(1, nil, "POST /ai/v1/chat/completions", %{"ket.request_id" => rid}),
        span.(2, 1, "ai.upstream", %{"ket.link.kind" => "ai_request", "ket.link.id" => air})
      ],
      vars: %{"request.type" => "ai", "response.status" => 200}
    }
  end

  defp body(post) do
    raw =
      if post.headers["content-encoding"] == "gzip", do: :zlib.gunzip(post.body), else: post.body

    {:ok, msg} = Decode.decode(:traces, :proto, raw)
    msg
  end

  defp proto_attr(attrs, key) do
    case Enum.find(attrs, &(&1.key == key)) do
      %{value: %{value: {_, v}}} -> v
      nil -> nil
    end
  end

  test "a collector, Zipkin and a Datadog OTLP intake receive kept request traces", c do
    f = c.f

    install(c, "otlp", "collector", %{
      "endpoint" => f.url <> "/collector",
      "signals" => ["request_traces"]
    })

    install(
      c,
      "otlp",
      "datadog",
      %{"endpoint" => f.url <> "/datadog", "signals" => ["request_traces"]},
      %{"headers" => %{"DD-API-KEY" => "dd-key", "dd-otlp-source" => "datadog"}}
    )

    install(c, "zipkin", "zipkin", %{"base_url" => f.url, "signals" => ["request_traces"]})

    install(c, "otlp", "scripts-only", %{
      "endpoint" => f.url <> "/scripts",
      "signals" => ["script_spans"]
    })

    :ok = Export.reload(c.env)

    Application.put_env(:ket, Store, enabled: true)
    t = kept_trace(c)
    :ok = Store.write(t, %{reason: :forced, ttl_days: 7})
    :ok = Export.flush()

    posts = Map.new(FakeObs.posts(f), &{&1.path, &1})

    assert Map.keys(posts) |> Enum.sort() == [
             "/api/v2/spans",
             "/collector/v1/traces",
             "/datadog/v1/traces"
           ]

    assert posts["/datadog/v1/traces"].headers["dd-api-key"] == "dd-key"

    for path <- ["/collector/v1/traces", "/datadog/v1/traces"] do
      [%{resource: res, scope_spans: [%{spans: spans}]}] = body(posts[path]).resource_spans
      assert proto_attr(res.attributes, "service.name") == "ket"
      assert proto_attr(res.attributes, "deployment.environment.name") == "prod"
      assert proto_attr(res.attributes, "service.instance.id") == to_string(node())
      assert length(spans) == 2
      assert Enum.all?(spans, &(proto_attr(&1.attributes, "ket.request_id") == t.request_id))
      ai = Enum.find(spans, &(&1.name == "ai.upstream"))
      assert proto_attr(ai.attributes, "ket.link.id") == t.air

      assert proto_attr(ai.attributes, "ket.link.url") ==
               "https://ket.example.com/acme/app/prod/ai/requests/#{t.air}"

      assert [%{span_id: _}] = ai.links
    end

    zipkin = posts["/api/v2/spans"].body |> Jason.decode!() |> Wire.from_zipkin()
    assert length(zipkin) == 2
    assert Enum.all?(zipkin, &(&1["attributes"]["ket.request_id"] == t.request_id))

    assert Enum.find(zipkin, &(&1["name"] == "ai.upstream"))["attributes"]["ket.link.url"] =~
             t.air
  end

  test "observability kinds offer the Ket data they can carry as signals" do
    {:ok, zipkin} = Kinds.fetch("zipkin")
    {:ok, loki} = Kinds.fetch("loki")
    {:ok, prom} = Kinds.fetch("prometheus")
    assert "request_traces" in zipkin.config_schema()["properties"]["signals"]["items"]["enum"]

    assert zipkin.config_schema()["properties"]["signals"]["default"]
           |> Enum.member?("request_traces")

    assert loki.config_schema()["properties"]["signals"]["items"]["enum"] ==
             ~w(script_logs crash_logs)

    refute Map.has_key?(prom.config_schema()["properties"], "signals")
  end

  # --- on-demand goldens ----------------------------------------------------------------------------------------

  @t0 1_793_491_200_000_000_000

  defp got do
    span = fn id, parent, name, kind, start, dur, extra ->
      Map.merge(
        %{
          span_id: id,
          parent_span_id: parent,
          name: name,
          kind: kind,
          status: "ok",
          status_message: nil,
          start_us: start,
          duration_us: dur,
          attributes: %{},
          events: [],
          links: []
        },
        extra
      )
    end

    %{
      trace: %{
        trace_id: "5b8efff798038103d269b633813fc60c",
        request_id: "req_01jf8x2m4kq7w3v9b5n6t0r1yz",
        node: "ket@app-1"
      },
      start_ns: @t0,
      spans: [
        span.(
          "eee19b7ec3c1b174",
          "a1b2c3d4e5f60718",
          "POST /ai/v1/chat/completions",
          "server",
          0,
          4_215,
          %{attributes: %{"http.response.status_code" => 200}}
        ),
        span.("eee19b7ec3c1b175", "eee19b7ec3c1b174", "ai.upstream", "client", 120, 4_000, %{
          status: "error",
          status_message: "upstream 529",
          attributes: %{
            "ket.link.kind" => "ai_request",
            "ket.link.id" => "air_01jf8x2m4kq7w3v9b5n6t0r1yz"
          },
          events: [%{name: "first_byte", offset_us: 900, attributes: %{"bytes" => 412}}],
          links: [
            %{
              trace_id: "0193a1b2c3d4e5f60718293a4b5c6d7e",
              span_id: "9f8e7d6c5b4a3921",
              attributes: %{"ket.link.kind" => "ai_request"}
            }
          ]
        })
      ]
    }
  end

  test "the on-demand files match their goldens per format", c do
    spans =
      got()
      |> TraceExport.spans(%{env_id: c.env}, "https://ket.example.com/acme/app/prod")
      |> Enum.map(&put_in(&1, ["resource", "ket.env_id"], "env_01h455vb4pex5vsknk084sn02q"))

    for {format, name} <- [
          {"otlp_json", "otlp.json"},
          {"zipkin_json", "zipkin.json"},
          {"jaeger_json", "jaeger.json"}
        ] do
      {:ok, file} = TraceExport.encode(format, spans)
      Golden.text!("wire", "request_traces", name, file.content <> "\n")
    end

    {:ok, proto} = TraceExport.encode("otlp_proto", spans)

    Golden.text!(
      "wire",
      "request_traces",
      "otlp.pb.hex",
      Base.encode16(proto.content, case: :lower) <> "\n"
    )

    {:ok, msg} = Decode.decode(:traces, :proto, proto.content)
    [%{scope_spans: [%{spans: [_, _]}]}] = msg.resource_spans

    assert {:error, %{code: :invalid_input}} = TraceExport.encode("csv", spans)
    # what Ket reads back from its own files is what it wrote
    {:ok, json} = TraceExport.encode("otlp_json", spans)
    back = json.content |> Jason.decode!() |> Otlp.spans()
    assert Enum.map(back, & &1["span_id"]) == ["eee19b7ec3c1b174", "eee19b7ec3c1b175"]
  end
end
