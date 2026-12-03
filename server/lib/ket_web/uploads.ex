defmodule KetWeb.Uploads do
  @moduledoc """
  `PUT /api/v1/uploads/<token>` (public listener, `api` role): streams the request body into the `Ket.Storage`
  key an upload token names (`Ket.Storage.presign_put/4`, e.g. a debug artifact from `artifacts.create_upload`).
  The token is the only credential: invalid is a 404, expired a 410. A body over the token's byte cap is refused
  with 413 (by `content-length` before reading, else when the stream passes it) and nothing is stored; the object
  is replaced atomically, so a reader never sees a partial upload. Answers 200 `{"size_bytes": n}`.

  Backup uploads (keys `_backups/uploads/<upl_id>`, `Ket.Backups.Transfer`, 13 §6.6) are resumable: each `PUT`
  carries `Content-Range: bytes <first>-<last>/<total>` (at most 64 MiB, `first` = the bytes received so far) and
  is answered 308 with `Range: bytes=0-<n-1>` and `{"received": n}`; `Content-Range: bytes */<total>` with an
  empty body asks for that state; a range that does not start at `received` is a 409 with the same state. The last
  chunk checks the file and answers 201 `{"backup_id", "received"}`. A `PUT` without `Content-Range` is the whole
  file in one go.
  """
  import Plug.Conn

  alias Ket.Backups.Transfer
  alias Ket.Error
  alias KetWeb.Problem

  @chunk 1_048_576

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: "PUT"} = conn, token) do
    with {:ok, %{key: key, max_bytes: max}} <- Ket.Storage.verify_put(token),
         false <- Transfer.key?(key) && {:backup, key},
         :ok <- declared_size(conn, max) do
      store(conn, key, max)
    else
      {:backup, key} -> backup(conn, key)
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

  # --- resumable backup uploads -------------------------------------------------------------------------------------

  defp backup(conn, key) do
    with {:ok, state} <- Transfer.upload_state(key),
         {:ok, range} <- content_range(conn) do
      backup_chunk(conn, state, range)
    else
      {:error, :not_found} -> Problem.send(conn, Error.new(:not_found, "no such upload"))
      {:error, message} -> Problem.send(conn, Error.new(:invalid_input, message))
    end
  end

  defp content_range(conn) do
    case get_req_header(conn, "content-range") do
      [] ->
        {:ok, :whole}

      ["bytes */" <> total] ->
        with {:ok, t} <- int(total), do: {:ok, {:status, t}}

      [value] ->
        chunk_range(Regex.run(~r/\Abytes (\d+)-(\d+)\/(\d+)\z/, value))

      _ ->
        {:error, "one content-range"}
    end
  end

  defp chunk_range([_, f, l, t]) do
    {f, l, t} = {String.to_integer(f), String.to_integer(l), String.to_integer(t)}

    cond do
      l < f or l >= t -> {:error, "content-range: first <= last < total"}
      l - f + 1 > Transfer.max_chunk() -> {:error, "a chunk carries at most 64 MiB"}
      true -> {:ok, {f, l, t}}
    end
  end

  defp chunk_range(_),
    do: {:error, "content-range: bytes <first>-<last>/<total> or bytes */<total>"}

  defp int(s) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "content-range: bytes */<total>"}
    end
  end

  defp backup_chunk(conn, state, {:status, _total}), do: received(conn, state.received, 308)

  defp backup_chunk(conn, state, :whole) do
    with {:ok, _n} <- write(conn, state, 0, :infinity) do
      finish(latest_conn(conn), state)
    end
    |> backup_result(conn, state)
  end

  defp backup_chunk(conn, state, {first, last, total}) do
    case write(conn, state, first, last - first + 1) do
      {:ok, n} when n == total ->
        finish(latest_conn(conn), %{state | received: n})

      {:ok, n} ->
        received(latest_conn(conn), n, 308)

      other ->
        backup_result(other, conn, state)
    end
  end

  # the whole upload replaces what arrived so far; the path is the staging file the signed token names
  # sobelow_skip ["Traversal.FileModule"]
  defp write(conn, state, 0, :infinity) do
    File.write!(state.path, "")
    Transfer.write(%{state | received: 0}, 0, body_stream(conn, :infinity), 1_099_511_627_776)
  end

  defp write(conn, state, offset, len) do
    if offset != state.received,
      do: {:error, {:offset, state.received}},
      else: Transfer.write(state, offset, body_stream(conn, len), len)
  end

  defp body_stream(conn, max) do
    me = self()

    Stream.resource(
      fn -> {conn, 0} end,
      fn
        :done -> {:halt, :done}
        {c, n} -> read(me, c, n, if(max == :infinity, do: 1_099_511_627_776, else: max))
      end,
      fn _ -> :ok end
    )
  end

  defp finish(conn, state) do
    case Transfer.finish(state) do
      {:ok, row} ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(201, Jason.encode!(%{backup_id: row.id, received: state.received}))

      {:error, %Error{} = e} ->
        Problem.send(conn, e)
    end
  end

  defp backup_result(%Plug.Conn{} = done, _conn, _state), do: done

  defp backup_result({:error, {:offset, n}}, conn, _state) do
    conn = latest_conn(conn)

    conn
    |> range_header(n)
    |> Problem.send(Error.new(:conflict, "the chunk must start at byte #{n}", %{received: n}))
  end

  defp backup_result({:error, :too_large}, conn, _state), do: too_large(latest_conn(conn))

  defp received(conn, n, status) do
    conn
    |> range_header(n)
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{received: n}))
  end

  # nothing received yet: no Range header (as resumable uploads elsewhere answer)
  defp range_header(conn, 0), do: conn
  defp range_header(conn, n), do: put_resp_header(conn, "range", "bytes=0-#{n - 1}")

  defp too_large(conn) do
    conn
    |> put_resp_header("connection", "close")
    |> Problem.send(Error.new(:payload_too_large, "the upload is larger than its link allows"))
  end
end
