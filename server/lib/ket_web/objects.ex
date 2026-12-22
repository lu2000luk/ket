defmodule KetWeb.Objects do
  @moduledoc """
  `GET /api/v1/objects/<token>` (public listener, `api` role): serves the `Ket.Storage` object a presigned token
  names (`Ket.Storage.presign_get/3`) as an attachment. The token is the only credential: an invalid one is a 404,
  an expired one a 410, so neither tells whether an object exists. Never cached by shared caches.

  Backup files (keys `_backups/<bkp_id>.ketbak`, `Ket.Backups.Transfer`, 13 §6.6) are served from the node's file
  or streamed from their remote destination, with `Range` support so a broken download resumes (206 with
  `Content-Range`; 416 for a range past the end).
  """
  import Plug.Conn

  alias Ket.Audit.SensitiveRead
  alias Ket.Backups.Transfer
  alias Ket.Error
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # type is from a closed list, served as an attachment with nosniff
  # path is Storage.local_path/1 of the key in an HMAC-signed token, validated and contained by Ket.Storage
  # sobelow_skip ["XSS.ContentType", "Traversal.SendFile"]
  def call(%{method: method} = conn, token) when method in ["GET", "HEAD"] do
    with {:ok, %{key: key, filename: name}} <- Ket.Storage.verify(token),
         false <- Transfer.key?(key) && {:backup, key, name},
         {:ok, body} <- source(key) do
      SensitiveRead.download(key, token, ip(conn), user_agent(conn))

      conn
      |> put_resp_content_type(type(name), nil)
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe(name)}"))
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_body(method, body)
    else
      {:backup, key, name} -> backup(conn, method, key, name, token)
      {:error, :expired} -> Problem.send(conn, Error.new(:gone, "the download link has expired"))
      _ -> Problem.send(conn, Error.new(:not_found, "no such object"))
    end
  end

  def call(conn, _token), do: Problem.send(conn, Error.new(:not_found, "no such route"))

  # --- backup files ------------------------------------------------------------------------------------------------

  # the path is the staged or local file of a catalog row the HMAC-signed token names
  # sobelow_skip ["Traversal.SendFile", "Traversal.FileModule"]
  defp backup(conn, method, key, name, token) do
    case Transfer.source(key) do
      {:file, path} -> backup_file(conn, method, path, {key, name, token})
      {:remote, s3, location} -> backup_remote(conn, method, s3, location, {key, name, token})
      {:error, _} -> Problem.send(conn, Error.new(:not_found, "no such object"))
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp backup_file(conn, method, path, {key, name, token}) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        SensitiveRead.download(key, token, ip(conn), user_agent(conn))

        ranged(conn, size, name, fn conn, status, first, len ->
          local(conn, method, status, path, first, len)
        end)

      _ ->
        Problem.send(conn, Error.new(:gone, "the backup file is no longer on the node"))
    end
  end

  defp backup_remote(conn, method, s3, location, {key, name, token}) do
    case Transfer.remote_size(s3, location) do
      {:ok, size} ->
        SensitiveRead.download(key, token, ip(conn), user_agent(conn))

        ranged(conn, size, name, fn conn, status, first, len ->
          remote(conn, method, status, s3, location, first, len)
        end)

      {:error, e} ->
        Problem.send(conn, e)
    end
  end

  defp ranged(conn, size, name, send) do
    conn =
      conn
      |> put_resp_content_type("application/vnd.ket.backup", nil)
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe(name)}"))
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("accept-ranges", "bytes")

    case range(get_req_header(conn, "range"), size) do
      :all ->
        send.(conn, 200, 0, size)

      {first, last} ->
        conn
        |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
        |> send.(206, first, last - first + 1)

      :unsatisfiable ->
        conn
        |> put_resp_header("content-range", "bytes */#{size}")
        |> send_resp(416, "")
    end
  end

  # one `bytes=` range (first-last, first-, or -suffix); several ranges or garbage get the whole file
  defp range(["bytes=" <> spec], size) do
    case Regex.run(~r/\A(\d*)-(\d*)\z/, spec) do
      [_, "", ""] -> :all
      [_, "", suffix] -> satisfiable(size - String.to_integer(suffix), size - 1, size)
      [_, f, ""] -> satisfiable(String.to_integer(f), size - 1, size)
      [_, f, l] -> satisfiable(String.to_integer(f), min(String.to_integer(l), size - 1), size)
      nil -> :all
    end
  end

  defp range(_, _size), do: :all

  defp satisfiable(first, last, size) when first < size and first <= last,
    do: {max(first, 0), last}

  defp satisfiable(_first, _last, _size), do: :unsatisfiable

  # sobelow_skip ["Traversal.SendFile"]
  defp local(conn, "HEAD", status, _path, _first, len),
    do: conn |> put_resp_header("content-length", to_string(len)) |> send_resp(status, "")

  # sobelow_skip ["Traversal.SendFile"]
  # the path comes from the catalog row the signed token names, never from the request
  defp local(conn, _method, status, path, first, len),
    do: send_file(conn, status, path, first, len)

  defp remote(conn, "HEAD", status, _s3, _key, _first, len),
    do: conn |> put_resp_header("content-length", to_string(len)) |> send_resp(status, "")

  defp remote(conn, _method, status, s3, key, first, len) do
    conn = send_chunked(conn, status)

    push = fn data, conn ->
      case chunk(conn, data) do
        {:ok, conn} -> conn
        {:error, _} -> throw({:client_gone, conn})
      end
    end

    case Transfer.stream_remote(s3, key, {first, first + len - 1}, conn, push) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  catch
    {:client_gone, conn} -> conn
  end

  # legal PDFs (22 §14.5) are opened with their document version's own key; a sealed object (06 §5.8) is opened chunk
  # by chunk into a chunked response, a plain one is sent as a file
  defp source(key) do
    case Ket.Legal.file(key) do
      {:ok, pdf} -> {:ok, {:stream, [pdf]}}
      :other -> object(key)
      error -> error
    end
  end

  defp object(key) do
    case Ket.Storage.local_path(key) do
      {:ok, path} -> {:ok, {:file, path}}
      {:error, :sealed} -> with({:ok, s} <- Ket.Storage.stream(key), do: {:ok, {:stream, s}})
      error -> error
    end
  end

  # sobelow_skip ["Traversal.SendFile"]
  defp send_body(conn, _method, {:file, path}), do: send_file(conn, 200, path)
  defp send_body(conn, "HEAD", {:stream, _}), do: send_resp(conn, 200, "")

  defp send_body(conn, _method, {:stream, stream}) do
    conn = send_chunked(conn, 200)

    Enum.reduce_while(stream, conn, fn chunk, conn ->
      case chunk(conn, chunk) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
  end

  defp ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
  defp user_agent(conn), do: conn |> get_req_header("user-agent") |> List.first()

  defp type(name) do
    cond do
      String.ends_with?(name, ".csv") -> "text/csv"
      String.ends_with?(name, ".json") -> "application/json"
      String.ends_with?(name, ".pdf") -> "application/pdf"
      String.ends_with?(name, ".jsonl") -> "application/x-ndjson"
      true -> "application/octet-stream"
    end
  end

  # the name was checked when the export was created; quotes and control characters never reach the header
  defp safe(name), do: String.replace(name, ~r/[^A-Za-z0-9._\- ]/, "_")
end
