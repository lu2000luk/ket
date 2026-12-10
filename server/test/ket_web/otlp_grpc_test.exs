defmodule KetWeb.OtlpGrpcTest do
  # #236 (12 §6.2): the OTLP/gRPC listener on a free port, driven by an HTTP/2 client sending what the Collector's
  # `otlp` exporter sends (the recorded collector requests, gzip-compressed messages, `authorization` metadata).
  # Uses the node's key cache and in-memory WAL: not async.
  use Ket.RepoCase, async: false

  alias Google.Rpc.{RetryInfo, Status}
  alias Ket.Fixtures.Otlp
  alias Ket.{IngestWALMemory, Keys, Tenancy}
  alias Ket.Otel.{Decode, Series}
  alias KetWeb.Edge.OtlpGrpc

  @paths %{
    traces: "/opentelemetry.proto.collector.trace.v1.TraceService/Export",
    logs: "/opentelemetry.proto.collector.logs.v1.LogsService/Export",
    metrics: "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export"
  }

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})

    IngestWALMemory.reset()
    if Process.whereis(Series), do: Series.reset(), else: start_supervised!(Series)
    [spec] = OtlpGrpc.child_specs(0)
    start_supervised!(spec)

    %{pk: pk, sk: sk}
  end

  # one unary call over h2c; returns {grpc-status, headers+trailers, reply message}
  defp call(signal, body, metadata, opts \\ []) do
    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", OtlpGrpc.port(), mode: :passive)

    {frame, enc} =
      if opts[:gzip] == false,
        do: {<<0, byte_size(body)::32, body::binary>>, []},
        else:
          (
            gz = :zlib.gzip(body)
            {<<1, byte_size(gz)::32, gz::binary>>, [{"grpc-encoding", "gzip"}]}
          )

    headers =
      [{"content-type", "application/grpc"}, {"te", "trailers"}, {"grpc-accept-encoding", "gzip"}] ++
        enc ++ metadata

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "POST", @paths[signal], headers, frame)
    {headers, data} = recv(conn, ref, [], "")
    Mint.HTTP2.close(conn)
    {String.to_integer(headers["grpc-status"]), headers, message(data)}
  end

  defp recv(conn, ref, headers, data) do
    {:ok, conn, responses} = Mint.HTTP2.recv(conn, 0, 5_000)

    Enum.reduce_while(responses, {headers, data}, fn
      {:headers, ^ref, h}, {hs, d} -> {:cont, {hs ++ h, d}}
      {:data, ^ref, bin}, {hs, d} -> {:cont, {hs, d <> bin}}
      {:done, ^ref}, acc -> {:halt, {:done, acc}}
      _, acc -> {:cont, acc}
    end)
    |> case do
      {:done, {hs, d}} -> {Map.new(hs), d}
      {hs, d} -> recv(conn, ref, hs, d)
    end
  end

  defp message(""), do: nil
  defp message(<<0, n::32, msg::binary-size(n)>>), do: msg
  defp message(<<1, n::32, msg::binary-size(n)>>), do: :zlib.gunzip(msg)

  defp auth(key), do: [{"authorization", "Bearer " <> key}]

  defp entries, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))

  test "the collector's three signals arrive over gRPC like over OTLP/HTTP", c do
    for {signal, n} <- [traces: 3, logs: 2, metrics: 6] do
      IngestWALMemory.reset()
      assert {0, _, reply} = call(signal, Otlp.proto_body(signal), auth(c.sk))
      assert Decode.decode_response(signal, :proto, reply) == {0, ""}
      assert length(entries()) == n, "#{signal}"
    end

    # uncompressed messages and the x-ket-key metadata
    IngestWALMemory.reset()
    assert {0, _, _} = call(:logs, Otlp.proto_body(:logs), [{"x-ket-key", c.sk}], gzip: false)
    assert length(entries()) == 2
  end

  test "overload is RESOURCE_EXHAUSTED with RetryInfo", c do
    IngestWALMemory.set_pressure(true)
    on_exit(fn -> IngestWALMemory.set_pressure(false) end)

    assert {8, headers, nil} = call(:traces, Otlp.proto_body(:traces), auth(c.sk))

    status =
      headers["grpc-status-details-bin"]
      |> Base.decode64!(padding: false)
      |> Status.decode()

    assert [%Google.Protobuf.Any{type_url: "type.googleapis.com/google.rpc.RetryInfo", value: v}] =
             status.details

    assert %RetryInfo{retry_delay: %Google.Protobuf.Duration{seconds: 30}} = RetryInfo.decode(v)

    assert entries() == []
  end

  test "keys and malformed requests map to non-retryable codes", c do
    assert {16, _, _} = call(:traces, Otlp.proto_body(:traces), [])
    assert {16, _, _} = call(:traces, Otlp.proto_body(:traces), auth("ket_sk_nope"))
    assert {7, _, _} = call(:metrics, Otlp.proto_body(:metrics), auth(c.pk))
    assert {3, _, _} = call(:traces, "\xFF\xFF\xFF", auth(c.sk))
    # a too large decompressed message has no RetryInfo, so the exporter drops it
    big = :binary.copy(<<0>>, 11 * 1024 * 1024)
    assert {8, headers, _} = call(:traces, big, auth(c.sk))
    refute Map.has_key?(headers, "grpc-status-details-bin")
  end

  test "an unset port starts nothing" do
    assert OtlpGrpc.child_specs(nil) == []
    base = [admin_port: 0, app_db_url: nil, ch_url: nil]
    grpc? = &Enum.any?(&1, fn s -> match?(%{start: {GRPC.Server.Adapters.Cowboy, _, _}}, s) end)

    refute grpc?.(Ket.Application.children([roles: [:edge], otlp_grpc_port: nil] ++ base))
    assert grpc?.(Ket.Application.children([roles: [:edge], otlp_grpc_port: 4317] ++ base))
    refute grpc?.(Ket.Application.children([roles: [:api], otlp_grpc_port: 4317] ++ base))
  end
end
