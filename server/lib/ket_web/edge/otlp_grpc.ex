defmodule KetWeb.Edge.OtlpGrpc do
  @moduledoc """
  OTLP/gRPC listener on `KET_OTLP_GRPC_PORT` (12 §6.2, #236): a separate Cowboy listener (`grpc_server`) of the
  `edge` role serving only the three `Export` RPCs (`opentelemetry.proto.collector.{trace,logs,metrics}.v1.*Service`).
  Unset port: nothing starts.

  A thin transport over the OTLP/HTTP receiver: the request message passes through undecoded (`Raw` codec, `Gzip`
  only marks compressed messages) and `Ket.Otel.export/1` does keys, settings, bounded decompression, decoding,
  limits, linking and the WAL exactly as for `POST /otlp/v1/*`. The key comes from the `authorization: Bearer <key>`
  or `x-ket-key` metadata (the Collector's `otlp` exporter `headers`).

  Errors follow the OTLP/gRPC retry rules: overload and rate limits are `RESOURCE_EXHAUSTED` with a
  `google.rpc.RetryInfo` detail (retryable), a too large request `RESOURCE_EXHAUSTED` without one (not retryable),
  bad keys `UNAUTHENTICATED`, refused keys `PERMISSION_DENIED`, malformed requests `INVALID_ARGUMENT`.
  """
  alias Google.Rpc.RetryInfo
  alias GRPC.Server.Adapters.Cowboy
  alias Ket.Error
  alias Ket.Ingest
  alias Ket.Ingest.Inflight

  # compressed bytes on the wire; Ket.Otel bounds the decompressed size (10 MiB, 1 MiB for a pk)
  @max_body 10 * 1024 * 1024 + 5

  defmodule Raw do
    @moduledoc "Pass-through codec: the handler gets the message bytes, `Ket.Otel` decodes them."
    @behaviour GRPC.Codec

    @impl true
    def name, do: "proto"

    @impl true
    def encode(data, _opts \\ []), do: IO.iodata_to_binary(data)

    @impl true
    def decode(data, _module), do: data
  end

  defmodule Gzip do
    @moduledoc """
    `grpc-encoding: gzip` (the Collector's default): a compressed message is handed on as `{:gzip, bytes}`, so
    `Ket.Otel.export/1` inflates it with its own bound instead of `:zlib.gunzip/1` without one.
    """
    @behaviour GRPC.Compressor

    @impl true
    def name, do: "gzip"

    @impl true
    def compress(data), do: :zlib.gzip(data)

    @impl true
    def decompress(data), do: {:gzip, data}
  end

  # one service + server per signal: each service has a single `Export` RPC. The request and response names are only
  # labels: the Raw codec never decodes into them.
  defmodule TracesService do
    @moduledoc false
    use GRPC.Service, name: "opentelemetry.proto.collector.trace.v1.TraceService"
    rpc(:Export, :export_trace_service_request, :export_trace_service_response)
  end

  defmodule LogsService do
    @moduledoc false
    use GRPC.Service, name: "opentelemetry.proto.collector.logs.v1.LogsService"
    rpc(:Export, :export_logs_service_request, :export_logs_service_response)
  end

  defmodule MetricsService do
    @moduledoc false
    use GRPC.Service, name: "opentelemetry.proto.collector.metrics.v1.MetricsService"
    rpc(:Export, :export_metrics_service_request, :export_metrics_service_response)
  end

  defmodule Traces do
    @moduledoc false
    alias KetWeb.Edge.OtlpGrpc

    use GRPC.Server,
      service: OtlpGrpc.TracesService,
      codecs: [Raw],
      compressors: [Gzip]

    def export(message, stream), do: OtlpGrpc.export(:traces, message, stream)
  end

  defmodule Logs do
    @moduledoc false
    alias KetWeb.Edge.OtlpGrpc

    use GRPC.Server, service: OtlpGrpc.LogsService, codecs: [Raw], compressors: [Gzip]
    def export(message, stream), do: OtlpGrpc.export(:logs, message, stream)
  end

  defmodule Metrics do
    @moduledoc false
    alias KetWeb.Edge.OtlpGrpc

    use GRPC.Server,
      service: OtlpGrpc.MetricsService,
      codecs: [Raw],
      compressors: [Gzip]

    def export(message, stream), do: OtlpGrpc.export(:metrics, message, stream)
  end

  defmodule Endpoint do
    @moduledoc false
    use GRPC.Endpoint

    run(KetWeb.Edge.OtlpGrpc.Traces)
    run(KetWeb.Edge.OtlpGrpc.Logs)
    run(KetWeb.Edge.OtlpGrpc.Metrics)
  end

  @doc "The listener's child specs: none without a port."
  @spec child_specs(:inet.port_number() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(port),
    do: [
      GRPC.Server.Supervisor.child_spec(Endpoint, port,
        max_body_size: @max_body,
        adapter_opts: [num_acceptors: 10]
      )
    ]

  @doc "The bound port (the configured one, or the one picked for port 0)."
  @spec port() :: :inet.port_number()
  def port, do: :ranch.get_port(inspect(Endpoint))

  @doc false
  @spec export(Ket.Otel.signal(), binary() | {:gzip, binary()}, GRPC.Server.Stream.t()) ::
          binary()
  def export(signal, message, stream) do
    {encoding, body} =
      case message do
        {:gzip, bin} -> {"gzip", bin}
        bin -> {nil, bin}
      end

    headers = stream.http_request_headers
    {peer, _port} = Cowboy.get_peer(stream.payload)
    ip = Ingest.client_ip(peer, headers["x-forwarded-for"])

    req = %{
      signal: signal,
      ip: ip,
      content_type: "application/x-protobuf",
      encoding: encoding,
      body: body
    }

    result =
      with {:ok, auth} <- Ket.Otel.authenticate(token(headers), signal, ip) do
        Inflight.run(fn -> Ket.Otel.export(Map.put(req, :auth, auth)) end)
      end

    case result do
      {:ok, resp, _type} ->
        IO.iodata_to_binary(resp)

      :full ->
        raise rpc_error(Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        raise rpc_error(e)
    end
  end

  defp token(%{"authorization" => "Bearer " <> t}), do: t
  defp token(headers), do: headers["x-ket-key"]

  @doc false
  # Ket error → gRPC status (OTLP/gRPC: RESOURCE_EXHAUSTED is retried only with RetryInfo)
  @spec rpc_error(Error.t()) :: GRPC.RPCError.t()
  def rpc_error(%Error{code: code, message: msg, details: details}) do
    case details[:retry_after] do
      secs when code in [:rate_limited, :unavailable] and is_integer(secs) ->
        GRPC.RPCError.exception(
          status: :resource_exhausted,
          message: msg,
          details: [retry_info(secs)]
        )

      _ ->
        GRPC.RPCError.exception(status: status(code), message: msg)
    end
  end

  defp status(:unauthenticated), do: :unauthenticated
  defp status(:forbidden), do: :permission_denied
  defp status(:unavailable), do: :unavailable
  defp status(c) when c in [:rate_limited, :payload_too_large], do: :resource_exhausted

  defp status(c) when c in [:invalid_frame, :unsupported_codec, :invalid_input],
    do: :invalid_argument

  defp status(_), do: :internal

  defp retry_info(secs) do
    %Google.Protobuf.Any{
      type_url: "type.googleapis.com/google.rpc.RetryInfo",
      value:
        RetryInfo.encode(%RetryInfo{
          retry_delay: %Google.Protobuf.Duration{seconds: secs}
        })
    }
  end
end
