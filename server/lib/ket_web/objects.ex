defmodule KetWeb.Objects do
  @moduledoc """
  `GET /api/v1/objects/<token>` (public listener, `api` role): serves the `Ket.Storage` object a presigned token
  names (`Ket.Storage.presign_get/3`) as an attachment. The token is the only credential: an invalid one is a 404,
  an expired one a 410, so neither tells whether an object exists. Never cached by shared caches.
  """
  import Plug.Conn

  alias Ket.Error
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # type is from a closed list, served as an attachment with nosniff
  # path is Storage.local_path/1 of the key in an HMAC-signed token, validated and contained by Ket.Storage
  # sobelow_skip ["XSS.ContentType", "Traversal.SendFile"]
  def call(%{method: method} = conn, token) when method in ["GET", "HEAD"] do
    with {:ok, %{key: key, filename: name}} <- Ket.Storage.verify(token),
         {:ok, path} <- Ket.Storage.local_path(key) do
      conn
      |> put_resp_content_type(type(name), nil)
      |> put_resp_header("content-disposition", ~s(attachment; filename="#{safe(name)}"))
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_file(200, path)
    else
      {:error, :expired} -> Problem.send(conn, Error.new(:gone, "the download link has expired"))
      _ -> Problem.send(conn, Error.new(:not_found, "no such object"))
    end
  end

  def call(conn, _token), do: Problem.send(conn, Error.new(:not_found, "no such route"))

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
