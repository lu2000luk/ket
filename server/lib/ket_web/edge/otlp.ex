defmodule KetWeb.Edge.Otlp do
  @moduledoc """
  `POST /otlp/v1/traces | logs | metrics` (12 §6.2): OTLP/HTTP with `Content-Type: application/x-protobuf` or
  `application/json` and `Content-Encoding` gzip, deflate or zstd, through the ingest admission path (02 §6.3): the
  key is checked before the body is read (`Authorization: Bearer <key>`, `x-ket-key`, or `?k=`), the request holds
  an in-flight slot and the body read has the ingest deadline. `Ket.Otel.export/1` does the rest.

  An OTel SDK or Collector points its `otlphttp` exporter at `https://<edge>/otlp` with the header
  `Authorization: Bearer <key>`; a KRM agent in OTLP mode sends its `ket_krm_` token (`Ket.Krm.Otlp`), Cloudflare
  the key bound to one destination (`Ket.Cloudflare.Otel`), and a peer its `ket_shr_` key with `ket-peer-instance`
  (`Ket.Peering.Push`). Errors are
  problem+json with the HTTP status OTLP clients retry on (429 and 503 carry `Retry-After`).
  """
  import Plug.Conn

  alias Ket.Cloudflare.Otel, as: CloudflareOtlp
  alias Ket.Error
  alias Ket.Ingest
  alias Ket.Ingest.Inflight
  alias Ket.Krm.Otlp, as: KrmOtlp
  alias Ket.Peering.Push

  @read_opts [read_length: 262_144, read_timeout: 5_000]

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(conn, signal) do
    conn = fetch_query_params(conn)
    signal = String.to_existing_atom(signal)
    ip = Ingest.client_ip(conn.remote_ip, header(conn, "x-forwarded-for"))

    with {:ok, auth} <- authenticate(conn, token(conn), signal, ip),
         :ok <- length_ok(conn, Ket.Otel.max_bytes(auth)),
         %Plug.Conn{} = conn <- Inflight.run(fn -> run(conn, signal, auth, ip) end) do
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        close(conn, e)
    end
  end

  # a KRM agent in OTLP mode (26 §8.3) sends its monitor token, another Ket instance its share key (21 §9.4)
  defp authenticate(conn, token, signal, ip) do
    cond do
      KrmOtlp.token?(token) ->
        KrmOtlp.authenticate(token, signal, ip)

      Push.token?(token) ->
        Push.authenticate(token, to_string(signal), ip, header(conn, "ket-peer-instance"))

      true ->
        key(token, signal, ip)
    end
  end

  # a key bound to a Cloudflare destination (28 §6.1) is refused by every other lookup
  defp key(token, signal, ip) do
    with {:error, %Error{code: :unauthenticated}} = e <- Ket.Otel.authenticate(token, signal, ip),
         :unbound <- CloudflareOtlp.authenticate(token, signal, ip),
         do: e
  end

  defp export(%{auth: %{destination: _}} = req), do: CloudflareOtlp.export(req)
  defp export(req), do: Ket.Otel.export(req)

  defp length_ok(conn, max) do
    case Integer.parse(header(conn, "content-length") || "0") do
      {n, _} when n > max -> {:error, Error.new(:payload_too_large, "the request is too large")}
      _ -> :ok
    end
  end

  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  # the body is an encoded OTLP response and the type one of two fixed OTLP media types, never request text
  defp run(conn, signal, auth, ip) do
    max = Ket.Otel.max_bytes(auth)

    case Inflight.deadline(Inflight.body_deadline(), fn -> read(conn, max) end) do
      {:ok, body, conn} ->
        req = %{
          signal: signal,
          auth: auth,
          ip: ip,
          content_type: conn |> header("content-type") |> downcase(),
          encoding: conn |> header("content-encoding") |> downcase(),
          origin: header(conn, "origin"),
          via: header(conn, "x-ket-forwarded"),
          body: body
        }

        case export(req) do
          {:ok, body, type} ->
            conn |> put_resp_content_type(type, nil) |> send_resp(200, body)

          {:error, e} ->
            KetWeb.Problem.send(conn, e)
        end

      {:error, e, conn} ->
        close(conn, e)
    end
  end

  defp read(conn, max) do
    case read_body(conn, [length: max] ++ @read_opts) do
      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _, conn} ->
        {:error, Error.new(:payload_too_large, "the request is larger than #{max} bytes"), conn}

      {:error, _} ->
        {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp close(conn, e),
    do: conn |> put_resp_header("connection", "close") |> KetWeb.Problem.send(e)

  defp token(conn) do
    case header(conn, "authorization") do
      "Bearer " <> t -> t
      _ -> header(conn, "x-ket-key") || conn.query_params["k"]
    end
  end

  defp downcase(nil), do: nil
  defp downcase(s), do: String.downcase(s)

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
