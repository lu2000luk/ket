defmodule KetWeb.Objects do
  @moduledoc """
  `GET /api/v1/objects/<token>` (public listener, `api` role): serves the `Ket.Storage` object a presigned token
  names (`Ket.Storage.presign_get/3`) as an attachment. The token is the only credential: an invalid one is a 404,
  an expired one a 410, so neither tells whether an object exists. Never cached by shared caches.
  """
  import Plug.Conn

  alias Ket.Audit.SensitiveRead
  alias Ket.Error
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # type is from a closed list, served as an attachment with nosniff
  # path is Storage.local_path/1 of the key in an HMAC-signed token, validated and contained by Ket.Storage
  # sobelow_skip ["XSS.ContentType", "Traversal.SendFile"]
  def call(%{method: method} = conn, token) when method in ["GET", "HEAD"] do
    with {:ok, %{key: key, filename: name}} <- Ket.Storage.verify(token),
         {:ok, body} <- source(key) do
      SensitiveRead.download(key, token, ip(conn), user_agent(conn))

      conn
      |> put_resp_content_type(type(name), nil)
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe(name)}"))
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_body(method, body)
    else
      {:error, :expired} -> Problem.send(conn, Error.new(:gone, "the download link has expired"))
      _ -> Problem.send(conn, Error.new(:not_found, "no such object"))
    end
  end

  def call(conn, _token), do: Problem.send(conn, Error.new(:not_found, "no such route"))

  # a sealed object (06 §5.8) is opened chunk by chunk into a chunked response, a plain one is sent as a file
  defp source(key) do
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
      String.ends_with?(name, ".jsonl") -> "application/x-ndjson"
      true -> "application/octet-stream"
    end
  end

  # the name was checked when the export was created; quotes and control characters never reach the header
  defp safe(name), do: String.replace(name, ~r/[^A-Za-z0-9._\- ]/, "_")
end
