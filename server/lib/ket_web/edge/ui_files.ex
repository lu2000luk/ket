defmodule KetWeb.Edge.UiFiles do
  @moduledoc """
  `GET /u/v1/<publishable key>/<sha256>.<ext>` (19 §7.2): the compiled files of custom UIs, content-addressed and
  public by design. The key (a `ket_pk_` only: a secret key never goes in a URL) names the env; a file the env does
  not use answers 404 (`Ket.UiKit.Delivery.served?/2`). Responses are `Cache-Control: public, max-age=31536000,
  immutable` with `Cross-Origin-Resource-Policy: cross-origin` (CORS `*` comes from the edge router), so a browser
  or a CDN keeps them and a new version is a new URL. The key sits in the path, not the query, so the relative
  imports between chunks (`./<sha256>.js`) resolve to the same env. `frame.html` and `frame.js` are the iframe host
  page of `sandbox: "iframe"` items. Requests take a token of the key's flag bucket.
  """
  import Plug.Conn

  alias Ket.Error
  alias Ket.Keys
  alias Ket.UiKit.Delivery
  alias KetWeb.Edge.Flags
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @immutable "public, max-age=31536000, immutable"

  @doc "Serves one file."
  def call(conn, pk, file) do
    with {:ok, a} <- auth(pk, ClientIP.ip(conn)),
         :ok <- Flags.rate(conn, a, :flags) do
      serve(conn, a, file)
    else
      {:error, %Error{} = e} -> Problem.send(conn, e)
    end
  end

  defp auth("ket_pk_" <> _ = pk, ip) do
    case Keys.authenticate_public(pk, ip) do
      {:ok, %{kind: :pk} = a} -> {:ok, a}
      _ -> {:error, Error.new(:unauthenticated, "a valid ket_pk_ key is required")}
    end
  end

  defp auth(_, _), do: {:error, Error.new(:unauthenticated, "a valid ket_pk_ key is required")}

  defp serve(conn, _a, "frame.html"),
    do:
      send_static(conn, "text/html; charset=utf-8", Delivery.frame_html(), "public, max-age=3600")

  defp serve(conn, _a, "frame.js"),
    do:
      send_static(
        conn,
        "text/javascript; charset=utf-8",
        Delivery.frame_js(),
        "public, max-age=3600"
      )

  defp serve(conn, a, file) do
    with type when is_binary(type) <- Delivery.content_type(file),
         true <- Delivery.served?(a.env_id, file),
         %{project_id: pid} <- Ket.Tenancy.get_environment(a.env_id),
         {:ok, bin} <- Delivery.file(pid, file) do
      conn
      # an SVG opened by itself runs no script on this origin (CSP of a script or style response is ignored)
      |> put_resp_header(
        "content-security-policy",
        "sandbox; default-src 'none'; style-src 'unsafe-inline'"
      )
      |> send_static(type, bin, @immutable)
    else
      _ -> Problem.send(conn, Error.new(:not_found, "no such UI file"))
    end
  end

  # bytes are the env's own compiled files or the fixed frame page, sent with their own content type
  # sobelow_skip ["XSS.SendResp"]
  defp send_static(conn, type, bin, cache) do
    conn
    |> put_resp_header("content-type", type)
    |> put_resp_header("cache-control", cache)
    |> put_resp_header("cross-origin-resource-policy", "cross-origin")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> send_resp(200, bin)
  end
end
