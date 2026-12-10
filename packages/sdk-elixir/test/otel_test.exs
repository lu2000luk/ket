defmodule KetSdk.OTelTest do
  # KetSdk.OTel.setup/1 against a mock OTLP endpoint and the trace headers on Ket calls (plan 21 §6.4, §6.5)
  use ExUnit.Case, async: false

  alias KetSdk.{FakeAdapter, Flags, JSON, OTel, Trace}

  @tp ~r/^00-[0-9a-f]{32}-[0-9a-f]{16}-01$/

  # a one-shot HTTP server: forwards each request's {path, headers, body} to the test and answers 200
  defp mock do
    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(l)
    test = self()
    spawn_link(fn -> serve(l, test) end)
    "http://127.0.0.1:#{port}"
  end

  defp serve(l, test) do
    {:ok, s} = :gen_tcp.accept(l)
    {head, body} = read(s, "")
    [line | hs] = String.split(head, "\r\n")
    [_, path, _] = String.split(line, " ")
    headers = for h <- hs, [k, v] = String.split(h, ": ", parts: 2), do: {String.downcase(k), v}
    send(test, {:otlp, path, headers, body})

    :gen_tcp.send(
      s,
      "HTTP/1.1 200 OK\r\ncontent-type: application/x-protobuf\r\ncontent-length: 0\r\n\r\n"
    )

    :gen_tcp.close(s)
    serve(l, test)
  end

  defp read(s, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, body] ->
        len =
          case Regex.run(~r/content-length: (\d+)/i, head) do
            [_, n] -> String.to_integer(n)
            _ -> 0
          end

        if byte_size(body) >= len, do: {head, body}, else: more(s, acc)

      _ ->
        more(s, acc)
    end
  end

  defp more(s, acc) do
    {:ok, d} = :gen_tcp.recv(s, 0, 5000)
    read(s, acc <> d)
  end

  defp attrs(kvs), do: for(%{key: k, value: %{value: {_, v}}} <- kvs, into: %{}, do: {k, v})

  test "config: the exporter and the SDK settings from the options and the env's tracing settings" do
    {otel, exp} =
      OTel.config("https://ket.test", "ket_sk_1", [version: "1.2.3"], %{
        "sample" => 0.25,
        "service" => "billing"
      })

    assert exp[:otlp_traces_endpoint] == "https://ket.test/otlp/v1/traces"
    assert exp[:otlp_headers] == [{"authorization", "Bearer ket_sk_1"}]
    assert exp[:otlp_protocol] == :http_protobuf
    assert otel[:sampler] == {:parent_based, %{root: {:trace_id_ratio_based, 0.25}}}
    assert otel[:resource]["service.name"] == "billing"
    assert otel[:resource]["service.version"] == "1.2.3"
    assert otel[:resource]["ket.source"] == "sdk:elixir"
    refute Map.has_key?(otel[:resource], "deployment.environment.name")
    assert OTel.setup(tracing: false) == :disabled
  end

  test "env_settings reads the bootstrap's tracing block" do
    me = self()

    t =
      Task.async(fn ->
        OTel.env_settings("http://ket.test", "ket_sk_1", {FakeAdapter, me})
      end)

    assert_receive {:ket_req, from, req}, 2000
    assert req.url == "http://ket.test/f/v1/bootstrap"
    assert {"authorization", "Bearer ket_sk_1"} in req.headers

    FakeAdapter.reply(
      from,
      {:ok, 200, [], JSON.encode!(%{tracing: %{enabled: true, sample: 0.5}})}
    )

    assert Task.await(t) == %{"enabled" => true, "sample" => 0.5}

    t =
      Task.async(fn ->
        OTel.setup(key: "k", host: "http://ket.test", adapter: {FakeAdapter, me})
      end)

    assert_receive {:ket_req, from, _}, 2000
    FakeAdapter.reply(from, {:ok, 200, [], JSON.encode!(%{tracing: %{enabled: false}})})
    assert Task.await(t) == :disabled
  end

  test "smoke: setup/1 exports a span with the 21 §6.1 resource to the OTLP endpoint; Ket calls carry its traceparent" do
    host = mock()

    assert :ok =
             OTel.setup(
               key: "ket_sk_smoke",
               host: host,
               service: "checkout",
               version: "2.0.0",
               environment: "test",
               env_settings: false
             )

    tracer = :opentelemetry.get_tracer(:ket_sdk_test)

    headers =
      :otel_tracer.with_span(tracer, "checkout.pay", %{}, fn _ -> Trace.headers() end)

    assert [{"traceparent", tp} | _] = headers
    assert tp =~ @tp

    :otel_tracer_provider.force_flush()
    assert_receive {:otlp, "/otlp/v1/traces", hs, body}, 10_000
    assert {"authorization", "Bearer ket_sk_smoke"} in hs

    req = :opentelemetry_exporter_trace_service_pb.decode_msg(body, :export_trace_service_request)
    [rs | _] = req.resource_spans
    res = attrs(rs.resource.attributes)
    assert res["service.name"] == "checkout"
    assert res["service.version"] == "2.0.0"
    assert res["deployment.environment.name"] == "test"
    assert res["ket.source"] == "sdk:elixir"
    [span] = for ss <- rs.scope_spans, s <- ss.spans, do: s
    assert span.name == "checkout.pay"
    assert Base.encode16(span.trace_id, case: :lower) == tp |> String.split("-") |> Enum.at(1)
  after
    Application.stop(:opentelemetry)
  end

  describe "Ket calls carry the caller's trace headers" do
    setup do
      name = :"ket_otel_flags_#{System.unique_integer([:positive])}"

      start_supervised!(
        {KetSdk,
         name: name,
         key: "ket_sk_test",
         host: "http://ket.test",
         adapter: {FakeAdapter, self()},
         flags: true,
         crashes: false,
         flush_interval: 600_000,
         shutdown_timeout: 100}
      )

      assert_receive {:ket_req, from, %{url: "http://ket.test/f/v1/rules"}}, 2000
      FakeAdapter.reply(from, {:ok, 200, [], JSON.encode!(%{version: 1, flags: []})})
      :ok = Flags.ready(name)
      on_exit(fn -> Trace.set_injector(nil) end)
      %{name: name}
    end

    test "bootstrap sends the injector's traceparent", %{name: name} do
      tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
      Trace.set_injector(fn -> [{"traceparent", tp}, {"tracestate", "k=v"}] end)
      t = Task.async(fn -> Flags.bootstrap(name, %{user: %{appId: "u1"}}) end)
      assert_receive {:ket_req, from, req}, 2000
      assert req.url == "http://ket.test/f/v1/evaluate"
      assert {"traceparent", tp} in req.headers
      assert {"tracestate", "k=v"} in req.headers
      FakeAdapter.reply(from, {:ok, 200, [], ~s({"version":1,"flags":{}})})
      assert {:ok, _} = Task.await(t)

      # an injector that fails never breaks the call
      Trace.set_injector(fn -> raise "boom" end)
      assert Trace.headers() == []
    end
  end
end
