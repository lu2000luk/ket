defmodule KetWeb.Icons do
  @moduledoc """
  `GET /api/v1/icons/<sha256>.<png|svg|webp>` (public listener, `api` role): an uploaded entity icon
  (`Ket.Icons`, owner item 3n). The content-addressed name is the credential, so no session is needed and the
  response is cached for a year (`immutable`). An unknown name is a 404. SVGs were sanitized on upload and are served
  with a CSP that allows no script, no external load and sandboxes the document.
  """
  import Plug.Conn

  alias Ket.Error
  alias KetWeb.Problem

  @spec call(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # type is one of three image types picked by the validated extension; the body is a stored, sanitized image
  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  def call(%{method: method} = conn, file) when method in ["GET", "HEAD"] do
    case Ket.Icons.fetch(file) do
      {:ok, body, type} ->
        conn
        |> put_resp_content_type(type, nil)
        |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
        |> put_resp_header("x-content-type-options", "nosniff")
        |> put_resp_header(
          "content-security-policy",
          "default-src 'none'; style-src 'unsafe-inline'; img-src data:; sandbox"
        )
        |> send_resp(200, if(method == "HEAD", do: "", else: body))

      {:error, :not_found} ->
        Problem.send(conn, Error.new(:not_found, "no such icon"))
    end
  end

  def call(conn, _file),
    do: Problem.send(conn, Error.new(:method_not_allowed, "icons are read with GET"))
end
