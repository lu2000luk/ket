defmodule KetWeb.UiPreview do
  @moduledoc """
  `GET /api/v1/ui-preview/<token>/<sha256>.<ext>` (public listener, `api` role; 19 §14, #376): the compiled UI Kit
  files of one project for a dashboard preview. The token comes from Op `ui_kit.preview_files` (a member with
  `ui:read`), is signed by `Ket.Storage.presign_get/3` for the key `ui/<project>/preview` and lasts an hour; it sits in
  the path so the chunks' relative imports stay under it. Any file of that project's store is served (content
  addressed, the same bytes the SDKs load); an invalid token or unknown file is a 404, an expired token a 410.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.UiKit.Delivery
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t(), String.t()) :: Plug.Conn.t()
  def call(%{method: method} = conn, token, file) when method in ["GET", "HEAD"] do
    with {:ok, %{key: key}} <- Ket.Storage.verify(token),
         ["ui", pid, "preview"] <- String.split(key, "/"),
         type when is_binary(type) <- Delivery.content_type(file),
         {:ok, bin} <- Delivery.file(pid, file) do
      send_file_body(conn, type, if(method == "HEAD", do: "", else: bin))
    else
      {:error, :expired} -> Problem.send(conn, Error.new(:gone, "the preview link has expired"))
      _ -> Problem.send(conn, Error.new(:not_found, "no such UI file"))
    end
  end

  def call(conn, _token, _file),
    do: Problem.send(conn, Error.new(:method_not_allowed, "UI files are read with GET"))

  # a compiled file of the project, sent with the type its validated extension names
  # sobelow_skip ["XSS.SendResp", "XSS.ContentType"]
  defp send_file_body(conn, type, bin) do
    conn
    |> put_resp_header("content-type", type)
    |> put_resp_header("cache-control", "private, max-age=3600")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header(
      "content-security-policy",
      "sandbox; default-src 'none'; style-src 'unsafe-inline'"
    )
    |> send_resp(200, bin)
  end
end
