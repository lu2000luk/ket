defmodule Ket.Telemetry.OtelTest do
  # 08 §8.2 (#125): Ket's own traces reach an OTLP collector when KET_TELEMETRY_OTLP_ENDPOINT is set; the root
  # sampler keeps edge and admin requests out
  use ExUnit.Case, async: false

  require OpenTelemetry.Tracer, as: Tracer

  alias Ket.Telemetry.Otel
  alias Ket.Telemetry.Otel.Sampler

  defmodule Collector do
    @moduledoc false
    # a fake OTLP/HTTP collector: decodes each export with the exporter's own protobuf modules
    @behaviour Plug
    def init(pid), do: pid

    def call(%{request_path: "/v1/traces"} = conn, pid) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        pid,
        {:export,
         :opentelemetry_exporter_trace_service_pb.decode_msg(body, :export_trace_service_request)}
      )

      Plug.Conn.send_resp(conn, 200, "")
    end

    def call(conn, _pid), do: Plug.Conn.send_resp(conn, 404, "")
  end

  defmodule Hello do
    @moduledoc false
    @behaviour Plug
    def init(o), do: o
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, "hi")
  end

  test "off without an endpoint; on with it, credentials redacted in the info" do
    assert Otel.config([]) == {[traces_exporter: :none], []}
    refute Otel.enabled?([])

    boot = [telemetry_otlp_endpoint: "http://u:pw@collector:4318", telemetry_sample_ratio: 0.5]
    {otel, exporter} = Otel.config(boot)
    assert otel[:traces_exporter] == :otlp and otel[:span_processor] == :batch
    assert otel[:resource] == %{service: %{name: "ket"}}
    assert {:parent_based, %{root: {Sampler, %{ratio: 0.5, ai_ratio: 0.001}}}} = otel[:sampler]

    assert exporter == [
             otlp_protocol: :http_protobuf,
             otlp_endpoint: "http://u:pw@collector:4318"
           ]

    assert Otel.info(boot) == %{
             enabled: true,
             endpoint: "http://u:[REDACTED]@collector:4318",
             sample_ratio: 0.5,
             ai_sample_ratio: 0.001
           }
  end

  test "KET_TELEMETRY_* vars" do
    assert {:ok, c} = Ket.Config.from_env(%{})

    assert {c[:telemetry_otlp_endpoint], c[:telemetry_sample_ratio],
            c[:telemetry_ai_sample_ratio]} == {nil, 0.01, 0.001}

    assert {:ok, c} =
             Ket.Config.from_env(%{
               "KET_TELEMETRY_OTLP_ENDPOINT" => "http://c:4318",
               "KET_TELEMETRY_SAMPLE_RATIO" => "1",
               "KET_TELEMETRY_AI_SAMPLE_RATIO" => "0"
             })

    assert {c[:telemetry_otlp_endpoint], c[:telemetry_sample_ratio],
            c[:telemetry_ai_sample_ratio]} ==
             {"http://c:4318", 1.0, 0.0}

    assert {:error, "KET_TELEMETRY_SAMPLE_RATIO: expected a number from 0 to 1" <> _} =
             Ket.Config.from_env(%{"KET_TELEMETRY_SAMPLE_RATIO" => "2"})

    assert {:error, "KET_TELEMETRY_OTLP_ENDPOINT" <> _} =
             Ket.Config.from_env(%{"KET_TELEMETRY_OTLP_ENDPOINT" => "collector"})
  end

  test "root sampling by path and kind" do
    assert Sampler.pick(:server, "/api/v1/orgs") == :ratio
    assert Sampler.pick(:server, "/mcp") == :ratio
    assert Sampler.pick(:server, "/") == :ratio
    assert Sampler.pick(:server, "/ai/v1/chat/completions") == :ai

    for p <-
          ~w(/i/v1/batch /f/v1 /c/v1/x /ofrep/v1/evaluate/flags /otlp/v1/traces /u/v1/k/f.js /metrics /_health/ready),
        do: assert(Sampler.pick(:server, p) == :off, p)

    assert Sampler.pick(:consumer, nil) == :ratio
    assert Sampler.pick(:client, nil) == :off
    assert Sampler.pick(:internal, nil) == :off
  end

  describe "export" do
    setup do
      {:ok, _} = Application.ensure_all_started(:inets)
      collector = start_supervised!({Bandit, plug: {Collector, self()}, port: 0, ip: :loopback})
      {:ok, {_ip, port}} = ThousandIsland.listener_info(collector)

      boot = [
        telemetry_otlp_endpoint: "http://127.0.0.1:#{port}",
        telemetry_sample_ratio: 1.0,
        telemetry_ai_sample_ratio: 0.0
      ]

      saved =
        {Application.get_all_env(:opentelemetry),
         Application.get_all_env(:opentelemetry_exporter)}

      {otel, exporter} = Otel.config(boot)
      restart_sdk(Keyword.put(otel, :span_processor, :simple), exporter)

      on_exit(fn ->
        detach_instrumentation()
        {otel0, exporter0} = saved
        restart_sdk(otel0, exporter0)
      end)

      %{boot: boot}
    end

    test "spans of sampled roots reach the collector with service.name=ket", %{boot: boot} do
      Tracer.with_span "GET /api/v1/x", %{kind: :server, attributes: %{"url.path": "/api/v1/x"}} do
        Tracer.with_span "child", %{} do
          :ok
        end
      end

      Tracer.with_span "POST /i/v1/batch", %{
        kind: :server,
        attributes: %{"url.path": "/i/v1/batch"}
      } do
        :ok
      end

      Tracer.with_span "POST /ai/v1/chat", %{
        kind: :server,
        attributes: %{"url.path": "/ai/v1/chat"}
      } do
        :ok
      end

      # Bandit's server span through the attached instrumentation, on a real listener
      :ok = Otel.setup(boot)
      server = start_supervised!({Bandit, plug: Hello, port: 0, ip: :loopback}, id: :hello)
      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      {:ok, {{_, 200, _}, _, ~c"hi"}} = :httpc.request(~c"http://127.0.0.1:#{port}/api/v1/hello")

      :ok = :otel_tracer_provider.force_flush()
      spans = collect([])
      names = Enum.map(spans, &elem(&1, 0))

      assert "GET /api/v1/x" in names and "child" in names
      refute "POST /i/v1/batch" in names
      refute "POST /ai/v1/chat" in names
      assert Enum.any?(spans, fn {_, attrs, _} -> attr(attrs, "url.path") == "/api/v1/hello" end)
      assert Enum.all?(spans, fn {_, _, service} -> service == "ket" end)
    end
  end

  # {span name, span attributes, resource service.name} of every export until the collector goes quiet
  defp collect(acc) do
    receive do
      {:export, req} ->
        spans =
          for rs <- req.resource_spans,
              ss <- rs.scope_spans,
              sp <- ss.spans,
              do:
                {to_string(sp.name), sp.attributes, attr(rs.resource.attributes, "service.name")}

        collect(acc ++ spans)
    after
      1_000 -> acc
    end
  end

  defp attr(attrs, key) do
    Enum.find_value(attrs, fn
      %{key: ^key, value: %{value: {_, v}}} -> to_string(v)
      _ -> nil
    end)
  end

  defp restart_sdk(otel, exporter) do
    :ok = Application.stop(:opentelemetry)

    for app <- [:opentelemetry, :opentelemetry_exporter],
        {k, _} <- Application.get_all_env(app),
        k != :included_applications,
        do: Application.delete_env(app, k)

    for {k, v} <- otel, do: Application.put_env(:opentelemetry, k, v)
    for {k, v} <- exporter, do: Application.put_env(:opentelemetry_exporter, k, v)
    {:ok, _} = Application.ensure_all_started(:opentelemetry)
  end

  defp detach_instrumentation do
    for %{id: id} <- :telemetry.list_handlers([]), otel_handler?(id), do: :telemetry.detach(id)
  end

  defp otel_handler?(id) when is_tuple(id),
    do: id |> Tuple.to_list() |> Enum.any?(&otel_handler?/1)

  defp otel_handler?(id) when is_atom(id),
    do: String.starts_with?(Atom.to_string(id), "Elixir.Opentelemetry")

  defp otel_handler?(id) when is_binary(id), do: String.starts_with?(id, "opentelemetry")
  defp otel_handler?(_), do: false
end
