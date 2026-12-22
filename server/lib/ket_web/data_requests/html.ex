defmodule KetWeb.DataRequests.Html do
  @moduledoc """
  Answers of the hosted data request pages (14 §16.1): the HTML of `Ket.DataRequests.Page` under a policy that allows
  this page's own style and script (a nonce), the form's logo, posts to this install and, with a captcha, the Cap
  server; framed only by the form's `allowed_origins`. Links to a page carry a secret, so nothing is cached, indexed
  or sent on as a referrer to other sites (`same-origin` and not `no-referrer`, which would make a post's `Origin`
  `null`). Also serves the two scripts.
  """
  import Plug.Conn

  alias Ket.DataRequests.{Assets, Definition, Form, Page}

  @doc "Sends `view` of form `f` (nil: a page without a form) in `locale`."
  @spec send(Plug.Conn.t(), pos_integer(), Form.t() | nil, String.t(), tuple()) :: Plug.Conn.t()
  # every value in the page is escaped by Ket.DataRequests.Page
  # sobelow_skip ["XSS.SendResp"]
  def send(conn, status, f, locale, view) do
    f = f || struct(Form, for({k, v} <- Definition.new(%{}), do: {String.to_existing_atom(k), v}))
    nonce = Base.encode64(:crypto.strong_rand_bytes(16))
    captcha = if elem(view, 0) == :form, do: elem(view, 1)[:captcha]
    script = "/p/v1/dsr/page.js?v=" <> Assets.get("page.js").hash
    html = Page.document(f, locale, view, nonce: nonce, script: script)

    conn
    |> put_resp_header("content-security-policy", csp(f, nonce, captcha))
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header("content-language", locale)
    |> noindex(view)
    |> put_resp_content_type("text/html")
    |> send_resp(status, if(conn.method == "HEAD", do: "", else: html))
  end

  defp noindex(conn, {:form, _}), do: conn
  defp noindex(conn, _view), do: put_resp_header(conn, "x-robots-tag", "noindex")

  defp csp(f, nonce, captcha) do
    ancestors =
      case f.protection["allowed_origins"] do
        [] -> "'none'"
        origins -> Enum.join(origins, " ")
      end

    script = "script-src 'nonce-#{nonce}'"

    [
      "default-src 'none'",
      "base-uri 'none'",
      "form-action 'self'",
      "frame-ancestors #{ancestors}",
      "img-src 'self' data:",
      "style-src 'nonce-#{nonce}'"
      | if captcha do
          cap = origin(captcha.script)

          [
            "#{script} #{cap} blob: 'wasm-unsafe-eval'",
            "connect-src #{cap}",
            "worker-src blob:"
          ]
        else
          [script]
        end
    ]
    |> Enum.join("; ")
  end

  defp origin(url) do
    %{scheme: scheme, authority: authority} = URI.parse(url)
    "#{scheme}://#{authority}"
  end

  @doc "`GET widget.js` and `page.js`: a year with the current `?v=`, else an hour."
  @spec script(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  # a file of the release
  # sobelow_skip ["XSS.SendResp"]
  def script(conn, name) do
    conn = fetch_query_params(conn)
    file = Assets.get(name)
    etag = ~s("#{file.hash}")

    cache =
      if conn.query_params["v"] == file.hash,
        do: "public, max-age=31536000, immutable",
        else: "public, max-age=3600"

    conn =
      conn
      |> put_resp_header("cache-control", cache)
      |> put_resp_header("etag", etag)
      |> put_resp_header("access-control-allow-origin", "*")
      |> put_resp_header("cross-origin-resource-policy", "cross-origin")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_content_type("text/javascript")

    cond do
      etag in get_req_header(conn, "if-none-match") -> send_resp(conn, 304, "")
      conn.method == "HEAD" -> send_resp(conn, 200, "")
      true -> send_resp(conn, 200, file.body)
    end
  end
end
