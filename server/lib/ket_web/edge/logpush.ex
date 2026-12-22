defmodule KetWeb.Edge.Logpush do
  @moduledoc """
  `POST /logpush/v1/<dataset>` (28 §10): Cloudflare Logpush's HTTP destination. The key comes in `Authorization` only
  (Cloudflare turns the `header_Authorization` parameter of `destination_conf` into that header); a key in the query
  string is never read. The key, then the WAL's pressure are checked before the body, which is read in pieces of
  256 KiB and handed to `Ket.Cloudflare.Logpush` as they come, for at most `KET_LOGPUSH_TIMEOUT_S`.

  Answers 200 with what was stored, 401, 404 (another dataset), 413 (over a limit), 400 (broken gzip) or 503 with
  `Retry-After`. Cloudflare sends a failed upload again; what was stored of it is not stored twice.
  """
  import Plug.Conn

  alias Ket.Cloudflare
  alias Ket.Cloudflare.Logpush
  alias Ket.Error
  alias Ket.Ingest
  alias Ket.Ingest.Inflight

  @read_opts [length: 262_144, read_length: 262_144, read_timeout: 15_000]

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(conn, dataset) do
    ip = Ingest.client_ip(conn.remote_ip, header(conn, "x-forwarded-for"))

    with {:ok, auth} <- Logpush.authenticate(token(conn), dataset, ip),
         :ok <- encoding(header(conn, "content-encoding")),
         :ok <- Logpush.admit(),
         {:ok, st} <- Logpush.open(auth),
         %Plug.Conn{} = conn <- Inflight.run(fn -> run(conn, st) end) do
      conn
    else
      :full ->
        close(conn, Error.new(:unavailable, "too many requests in flight", %{retry_after: 1}))

      {:error, %Error{} = e} ->
        close(conn, e)
    end
  end

  defp run(conn, st) do
    ms = Cloudflare.setting(:logpush_timeout_s) * 1000

    case Inflight.deadline(ms, fn -> read(conn, st) end) do
      {:ok, summary, conn} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(summary))

      {:error, e, conn} ->
        close(conn, e)
    end
  end

  defp read(conn, st) do
    case read_body(conn, @read_opts) do
      {:ok, data, conn} ->
        with {:ok, st} <- Logpush.feed(st, data), {:ok, summary} <- Logpush.finish(st) do
          {:ok, summary, conn}
        else
          {:error, e} -> {:error, e, conn}
        end

      {:more, data, conn} ->
        case Logpush.feed(st, data) do
          {:ok, st} -> read(conn, st)
          {:error, e} -> {:error, e, conn}
        end

      {:error, _} ->
        Logpush.close(st)
        {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  # gzip is told by its first bytes; another encoding would only give unreadable lines
  defp encoding(e) do
    if String.downcase(e || "") in ["", "gzip", "x-gzip", "identity"],
      do: :ok,
      else:
        {:error,
         Error.new(
           :unsupported_codec,
           "Ket reads gzip or plain Logpush bodies, not #{String.slice(e, 0, 32)}."
         )}
  end

  # the rest of a refused body is not read
  defp close(conn, e),
    do: conn |> put_resp_header("connection", "close") |> KetWeb.Problem.send(e)

  defp token(conn) do
    case header(conn, "authorization") do
      "Bearer " <> t -> t
      _ -> nil
    end
  end

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
