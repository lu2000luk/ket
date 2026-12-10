defmodule Ket.Traces.ExportTest do
  # #401 (21 §5.1): request_traces.export over a kept trace stored on every shared-suite backend: the four file
  # formats carry ket.request_id, ket.link.* with ket.link.url and span links on the documented resource; they read
  # back with Ket's own decoders (OTLP JSON and protobuf, Zipkin v2, Jaeger); include_federated adds the customer's
  # stored spans of the same trace on the request's clock; a destination gets the trace in its own wire format
  # (Ket.Test.FakeObs as an OTLP collector and as Zipkin); a send needs integrations:read. Not async: the memory WAL
  # and the app env are node-global.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, IngestWALMemory, Ops, Repo, Tenancy}
  alias Ket.Ingest.Rows
  alias Ket.Integrations.Kinds.Otlp, as: OtlpKind
  alias Ket.Integrations.Obs.{Otlp, Wire}
  alias Ket.Otel.Decode
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.{ConnectorsFixture, FakeObs}
  alias Ket.Traces.Store

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx} do
    Application.put_env(:ket, Store, enabled: true)
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    Application.put_env(:ket, OtlpKind, allow_hosts: ["127.0.0.1"])
    restore = ConnectorsFixture.allow_hosts()
    IngestWALMemory.reset()

    on_exit(fn ->
      Application.put_env(:ket, Store, enabled: false)
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, OtlpKind)
      restore.()
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    admin = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: admin.id, role: "admin"})

    %{
      env: env.id,
      org: org.id,
      project: prj.id,
      fx: fx,
      conn: F.db_conn(fx),
      admin: %Actor{kind: :member, id: admin.id, org_id: org.id}
    }
  end

  @customer <<0xC1::64>>

  # a kept AI request whose root is the child of the customer's span `@customer` (an adopted traceparent)
  defp trace(env) do
    t0 = System.os_time(:nanosecond) - 60_000_000_000
    <<_::48, rest::80>> = :crypto.strong_rand_bytes(16)
    rid = Ket.ID.encode("req", <<div(t0, 1_000_000)::48, rest::80>>)
    air = Ket.ID.generate("air")
    inv = Ket.ID.generate("inv")

    %{
      trace_id: :crypto.strong_rand_bytes(16),
      root_span_id: <<1::64>>,
      parent_span_id: @customer,
      tracestate: nil,
      request_id: rid,
      start_unix_ns: t0,
      duration_ns: 5_000_000,
      ttfb_ns: 1_000_000,
      response_end_ns: 4_000_000,
      recording: :full,
      env_id: env,
      span_count: 3,
      error_count: 0,
      dropped: 0,
      late: 0,
      truncated: false,
      client_request_id: nil,
      air: air,
      inv: inv,
      spans: [
        span(1, 0xC1, "POST /ai/v1/chat/completions", 0, 5_000_000, %{
          "http.response.status_code" => 200
        }),
        span(2, 1, "ai.upstream", 100_000, 3_900_000, %{
          "ket.link.kind" => "ai_request",
          "ket.link.id" => air
        }),
        %{
          span(3, 1, "script.invoke", 4_100_000, 4_900_000, %{
            "ket.link.kind" => "script_invocation",
            "ket.link.id" => inv
          })
          | events: [%{name: "log", at: 4_200_000, attrs: %{"msg" => "done"}}]
        }
      ],
      vars: %{
        "request.type" => "ai",
        "request.route" => "/ai/v1/chat/completions",
        "request.method" => "POST",
        "request.listener" => "public",
        "response.status" => 200,
        "ai.model" => "smart"
      }
    }
  end

  defp span(id, parent, name, start, stop, attrs),
    do: %{
      id: <<id::64>>,
      parent: parent && <<parent::64>>,
      name: name,
      kind: if(parent == 0xC1, do: :server, else: :internal),
      start: start,
      end: stop,
      status: :ok,
      message: nil,
      attrs: attrs,
      events: []
    }

  # the kept trace through the WAL record encoding, plus the customer's own span (service checkout, 1 ms before
  # the request, 10 ms long) in otel_spans
  defp store!(c, t) do
    IngestWALMemory.reset()
    :ok = Store.write(t, %{reason: :slow, ttl_days: 7})
    [{env, entries}] = IngestWALMemory.appended()

    {:otel_span, root} =
      Enum.find(entries, &match?({:otel_span, %{parent_span_id: "00000000000000c1"}}, &1))

    customer =
      {:otel_span,
       %{
         root
         | service_name: "checkout",
           span_id: "00000000000000c1",
           parent_span_id: "",
           name: "GET /checkout",
           kind: 2,
           start_ns: root.start_ns - 1_000_000,
           duration_ns: 10_000_000,
           ts: div(root.start_ns - 1_000_000, 1_000_000),
           scope_name: "checkout",
           resource_attrs: Jason.encode!(%{"service.name" => "checkout"}),
           attrs: Jason.encode!(%{"http.route" => "/checkout"}),
           events: "[]",
           links: "[]"
       }}

    for {table, es} <- Enum.group_by([customer | entries], &Rows.table/1) do
      {_n, data} = Rows.encode(table, env, es)

      :ok =
        Ket.Analytics.insert_encoded("#{c.fx.db}.#{table}", data,
          columns: Rows.columns(table),
          conn: c.fx.w
        )
    end

    t
  end

  defp export(c, t, extra \\ %{}, actor \\ nil),
    do:
      Ops.run(
        "request_traces.export",
        actor || c.admin,
        Map.merge(%{env_id: c.env, id: t.request_id}, extra),
        conn: c.conn,
        database: c.fx.db
      )

  defp hex(bin), do: Base.encode16(bin, case: :lower)

  test "otlp_json carries the documented attributes, resource and span links", c do
    t = store!(c, trace(c.env))
    assert {:ok, out} = export(c, t)
    assert out.format == "otlp_json" and out.encoding == "utf8" and out.sent == nil
    assert out.filename == "#{t.request_id}.otlp.json" and out.content_type == "application/json"
    assert out.span_count == 3 and out.customer_span_count == 0 and out.sources == []
    assert out.trace_id == hex(t.trace_id) and out.bytes == byte_size(out.content)

    req = Jason.decode!(out.content)

    [%{"resource" => res, "scopeSpans" => [%{"scope" => %{"name" => "ket"}, "spans" => spans}]}] =
      req["resourceSpans"]

    res = Otlp.attrs(res["attributes"])
    assert res["service.name"] == "ket" and res["deployment.environment.name"] == "prod"
    assert res["ket.env_id"] == c.env and is_binary(res["service.instance.id"])

    assert Enum.all?(spans, &(Otlp.attrs(&1["attributes"])["ket.request_id"] == t.request_id))
    root = Enum.find(spans, &(&1["name"] == "POST /ai/v1/chat/completions"))
    assert root["parentSpanId"] == "00000000000000c1" and root["kind"] == 2
    ai = Enum.find(spans, &(&1["name"] == "ai.upstream"))
    attrs = Otlp.attrs(ai["attributes"])
    assert attrs["ket.link.kind"] == "ai_request" and attrs["ket.link.id"] == t.air
    assert attrs["ket.link.url"] == "https://ket.example.com/acme/app/prod/ai/requests/#{t.air}"
    assert [%{"spanId" => _, "traceId" => _}] = ai["links"]
    script = Enum.find(spans, &(&1["name"] == "script.invoke"))
    assert [%{"name" => "log"}] = script["events"]

    # the absolute times are the recorded ones
    assert String.to_integer(root["startTimeUnixNano"]) == t.start_unix_ns
    assert String.to_integer(ai["endTimeUnixNano"]) == t.start_unix_ns + 3_900_000
  end

  test "otlp_proto, zipkin_json and jaeger_json read back as the same spans", c do
    t = store!(c, trace(c.env))
    {:ok, json} = export(c, t)
    want = json.content |> Jason.decode!() |> Otlp.spans() |> Enum.map(&key/1) |> Enum.sort()

    assert {:ok, proto} = export(c, t, %{format: "otlp_proto"})
    assert proto.encoding == "base64" and proto.content_type == "application/x-protobuf"
    assert proto.filename == "#{t.request_id}.otlp.pb"
    {:ok, msg} = Decode.decode(:traces, :proto, Base.decode64!(proto.content))
    [%{scope_spans: [%{spans: pspans}]}] = msg.resource_spans

    assert pspans |> Enum.map(&Base.encode16(&1.span_id, case: :lower)) |> Enum.sort() ==
             want |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    assert {:ok, zipkin} = export(c, t, %{format: "zipkin_json"})
    back = zipkin.content |> Jason.decode!() |> Wire.from_zipkin()
    assert back |> Enum.map(&key/1) |> Enum.sort() == want

    assert Enum.all?(
             back,
             &(&1["service"] == "ket" and &1["attributes"]["ket.request_id"] == t.request_id)
           )

    assert {:ok, jaeger} = export(c, t, %{format: "jaeger_json"})
    assert jaeger.filename == "#{t.request_id}.jaeger.json"
    decoded = Jason.decode!(jaeger.content)
    [%{"processes" => %{"p1" => %{"serviceName" => "ket"}}}] = decoded["data"]
    back = Wire.from_jaeger(decoded)
    assert back |> Enum.map(&key/1) |> Enum.sort() == want
    assert Enum.find(back, &(&1["name"] == "ai.upstream"))["attributes"]["ket.link.id"] == t.air
  end

  # Zipkin and Jaeger keep microseconds
  defp key(s),
    do:
      {s["span_id"], s["parent_span_id"], s["name"], div(s["start_ns"], 1000),
       div(s["end_ns"], 1000)}

  test "include_federated adds the customer's stored spans on the request's clock", c do
    t = store!(c, trace(c.env))
    assert {:ok, out} = export(c, t, %{include_federated: true})
    assert out.span_count == 3 and out.customer_span_count == 1
    assert [%{name: "local", status: "ok", spans: 1}] = out.sources

    spans = out.content |> Jason.decode!() |> Otlp.spans()
    customer = Enum.find(spans, &(&1["service"] == "checkout"))
    root = Enum.find(spans, &(&1["name"] == "POST /ai/v1/chat/completions"))
    assert customer["span_id"] == "00000000000000c1" and customer["name"] == "GET /checkout"
    assert root["parent_span_id"] == customer["span_id"]
    assert customer["start_ns"] == t.start_unix_ns - 1_000_000
    assert customer["end_ns"] == customer["start_ns"] + 10_000_000
  end

  test "a destination gets the trace in its own wire format; a send needs integrations:read", c do
    f = FakeObs.start()
    on_exit(fn -> FakeObs.stop(f) end)

    {:ok, collector} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "otlp",
        name: "collector",
        config: %{"endpoint" => f.url, "protocol" => "http/json", "compression" => "none"},
        credentials: %{"headers" => %{"Authorization" => "Bearer otlp-token"}}
      })

    {:ok, zipkin} =
      Ops.run("integrations.create", c.admin, %{
        org_id: c.org,
        project_id: c.project,
        kind: "zipkin",
        name: "zipkin",
        config: %{"base_url" => f.url}
      })

    t = store!(c, trace(c.env))

    assert {:ok, out} = export(c, t, %{destination: collector.id})
    assert out.sent == %{integration_id: collector.id, name: "collector", kind: "otlp"}
    assert out.content == nil and out.format == nil

    assert {:ok, %{sent: %{kind: "zipkin"}}} = export(c, t, %{destination: zipkin.id})
    [otlp, zip] = FakeObs.posts(f)
    assert otlp.path == "/v1/traces" and otlp.headers["authorization"] == "Bearer otlp-token"
    spans = otlp.body |> Jason.decode!() |> Otlp.spans()
    assert length(spans) == 3
    assert Enum.all?(spans, &(&1["attributes"]["ket.request_id"] == t.request_id))
    assert zip.path == "/api/v2/spans"
    assert zip.body |> Jason.decode!() |> Wire.from_zipkin() |> length() == 3

    assert {:error, %{code: :not_found}} =
             export(c, t, %{destination: "int_01h455vb4pex5vsknk084sn02q"})

    # a key scoped to analytics:read reads but may not send
    actor = %Actor{c.admin | scopes: ["analytics:read"]}
    assert {:error, %{code: :forbidden}} = export(c, t, %{destination: collector.id}, actor)
    assert {:ok, %{format: "otlp_json"}} = export(c, t, %{}, actor)
  end
end
