defmodule KetWeb.Uploads do
  @moduledoc """
  `PUT /api/v1/uploads/<token>` (public listener, `api` role): streams the request body into the `Ket.Storage`
  key an upload token names (`Ket.Storage.presign_put/4`, e.g. a debug artifact from `artifacts.create_upload`).
  The token is the only credential: invalid is a 404, expired a 410. A body over the token's byte cap is refused
  with 413 (by `content-length` before reading, else when the stream passes it) and nothing is stored; the object
  is replaced atomically, so a reader never sees a partial upload. Answers 200 `{"size_bytes": n}`.
  """
  import Plug.Conn

  alias Ket.Error
  alias KetWeb.Problem

  @chunk 1_048_576

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: "PUT"} = conn, token) do
    with {:ok, %{key: key, max_bytes: max}} <- Ket.Storage.verify_put(token),
         :ok <- declared_size(conn, max) do
      store(conn, key, max)
    else
      {:error, :expired} -> Problem.send(conn, Error.new(:gone, "the upload link has expired"))
      {:error, :too_large} -> too_large(conn)
      _ -> Problem.send(conn, Error.new(:not_found, "no such upload"))
    end
  end

  def call(conn, _token),
    do: Problem.send(conn, Error.new(:method_not_allowed, "uploads take PUT"))

  defp declared_size(conn, max) do
    case get_req_header(conn, "content-length") do
      [n] ->
        case Integer.parse(n) do
          {len, ""} when len > max -> {:error, :too_large}
          _ -> :ok
        end

      _ ->
        :ok
    end
  end

  defp store(conn, key, max) do
    me = self()

    # Ket.Storage consumes the stream in this process; each read hands the newest conn back by message, so the
    # response goes out on it even when the stream stops early
    stream =
      Stream.resource(
        fn -> {conn, 0} end,
        fn
          :done -> {:halt, :done}
          {c, n} -> read(me, c, n, max)
        end,
        fn _ -> :ok end
      )

    result = Ket.Storage.put(key, stream)
    conn = latest_conn(conn)

    case result do
      {:ok, bytes} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(%{size_bytes: bytes}))

      {:error, {:throw, :too_large}} ->
        too_large(conn)

      {:error, _} ->
        Problem.send(conn, Error.new(:unavailable, "the upload could not be stored"))
    end
  end

  defp read(me, c, n, max) do
    {data, c, more?} =
      case read_body(c, length: @chunk, read_length: @chunk, read_timeout: 60_000) do
        {:ok, data, c} -> {data, c, false}
        {:more, data, c} -> {data, c, true}
        {:error, reason} -> throw({:read, reason})
      end

    send(me, {:upload_conn, c})
    n = n + byte_size(data)
    if n > max, do: throw(:too_large)
    {[data], if(more?, do: {c, n}, else: :done)}
  end

  defp latest_conn(conn) do
    receive do
      {:upload_conn, c} -> latest_conn(c)
    after
      0 -> conn
    end
  end

  defp too_large(conn) do
    conn
    |> put_resp_header("connection", "close")
    |> Problem.send(Error.new(:payload_too_large, "the upload is larger than its link allows"))
  end
end
