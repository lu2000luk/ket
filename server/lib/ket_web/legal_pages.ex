defmodule KetWeb.LegalPages do
  @moduledoc """
  The public pages of the built-in e-signature (22 §14, #426), no key and no session. They work without JavaScript
  (typed signatures only); the script adds drawing, a live preview and hashing in the browser.

    * `GET /p/v1/sign/<token>`: whatever the signer may see now (`Ket.Legal.Signing.gate/2`): a check, the document
      with the signing form, or how it ended. Forms post to the same address with `step` (`access`, `send_code`,
      `code`, `sign`, `decline`) and every success is a redirect. Passed checks are in a signed `HttpOnly` cookie of
      this path.
    * `GET /p/v1/sign/<token>/document.pdf` and `signed.pdf`: the document, and the signed file once everybody has.
    * `GET|POST /p/v1/legal/verify`: whether this install issued an exact file, by upload or SHA-256 (`?sha256=`).
    * `GET /p/v1/sign/{sign.js,hand-*.woff2}`: files of the release.
  """
  import Plug.Conn

  alias Ket.DataRequests.Mail
  alias Ket.{Error, Ingest}
  alias Ket.Legal.{Documents, Envelopes, Signing, SignText, SignTokens}
  alias KetWeb.LegalPages.Html
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @reads ["GET", "HEAD"]
  @form_bytes 2 * 1024 * 1024
  @cookie "ket_sign"

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(%{method: m} = conn, ["sign", name] = path) when m in @reads do
    if file = Html.asset(name), do: Html.send_asset(conn, file), else: page(conn, path)
  end

  def call(conn, path), do: page(conn, path)

  defp page(conn, path) do
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("x-robots-tag", "noindex")

    case Ingest.RateLimit.check_legal(ClientIP.ip(conn)) do
      :ok ->
        route(conn, conn.method, path)

      {:error, seconds} ->
        conn |> put_resp_header("retry-after", "#{seconds}") |> message(429, "err_rate")
    end
  end

  # --- signing ------------------------------------------------------------------------------------------------------

  defp route(conn, m, ["sign", token]) when m in @reads do
    with_view(conn, token, fn conn, v ->
      Signing.opened(v, client(conn))
      show(conn, 200, v, %{})
    end)
  end

  defp route(conn, "POST", ["sign", token]) do
    with_view(conn, token, fn conn, v ->
      case parse(conn, @form_bytes) do
        {:ok, conn} -> step(conn, v, conn.body_params["step"], conn.body_params)
        {:error, _} -> show(conn, 400, v, %{errors: %{"form" => "err_unavailable"}})
      end
    end)
  end

  defp route(conn, m, ["sign", token, name])
       when m in @reads and name in ["document.pdf", "signed.pdf"] do
    with_view(conn, token, fn conn, v ->
      case {Signing.gate(v, passed(conn, v)), name} do
        {state, "document.pdf"} when state in [:sign, :signed, :complete] ->
          pdf(conn, v, Documents.pdf(v.version), "pdf")

        {:complete, "signed.pdf"} ->
          pdf(conn, v, Envelopes.final_pdf(v.envelope), "signed")

        _ ->
          # the page asks for the missing check, or says that there is no file
          see(conn, v)
      end
    end)
  end

  # --- verification -------------------------------------------------------------------------------------------------

  defp route(conn, m, ["legal", "verify"]) when m in @reads do
    conn = fetch_query_params(conn)
    verify(conn, conn.query_params["sha256"])
  end

  defp route(conn, "POST", ["legal", "verify"]) do
    max = Documents.max_mb() + 5

    case parse(conn, max * 1024 * 1024) do
      {:ok, conn} ->
        verify(conn, hash(conn.body_params), :posted)

      {:error, %{code: :payload_too_large}} ->
        Html.verify(conn, 413, locale(conn), %{error: "err_file_size", vars: %{"max" => max}})

      {:error, _} ->
        verify(conn, "", :posted)
    end
  end

  defp route(conn, m, _path) when m in @reads, do: message(conn, 404, "link")

  defp route(conn, _m, _path),
    do:
      Problem.send(
        conn,
        Error.new(:method_not_allowed, "this path takes no #{conn.method} request")
      )

  defp verify(conn, hash, posted \\ nil)

  defp verify(conn, none, nil) when none in [nil, ""],
    do: Html.verify(conn, 200, locale(conn), %{})

  defp verify(conn, hash, _posted) do
    hash =
      if is_binary(hash), do: hash |> String.replace(~r/\s/, "") |> String.downcase(), else: ""

    if hash =~ ~r/\A[0-9a-f]{64}\z/ do
      case Envelopes.verify_hash(hash) do
        {:ok, found} -> Html.verify(conn, 200, locale(conn), %{hash: hash, found: found})
        :error -> Html.verify(conn, 200, locale(conn), %{hash: hash, found: nil})
      end
    else
      Html.verify(conn, 400, locale(conn), %{error: "err_file"})
    end
  end

  # the file is read once for its hash and never kept; the path is Plug's own temporary file
  # sobelow_skip ["Traversal.FileModule"]
  defp hash(%{"file" => %Plug.Upload{path: path}}) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp hash(%{"hash" => hash}), do: hash
  defp hash(_), do: ""

  # --- steps --------------------------------------------------------------------------------------------------------

  defp step(conn, v, "access", p),
    do: check(conn, v, "access", Signing.access(v, p["code"], client(conn)))

  defp step(conn, v, "code", p),
    do: past(conn, v, fn -> check(conn, v, "code", Signing.code(v, p["code"], client(conn))) end)

  defp step(conn, v, "send_code", _p) do
    past(conn, v, fn ->
      case Signing.send_code(v) do
        :ok -> see(conn, v)
        {:error, key} -> show(conn, 429, v, %{errors: %{"code" => key}})
      end
    end)
  end

  defp step(conn, v, "sign", p) do
    if Signing.gate(v, passed(conn, v)) == :sign do
      case Signing.sign(v, p, client(conn)) do
        {:ok, _} -> see(conn, v)
        {:invalid, errors} -> show(conn, 422, v, %{errors: errors, values: p})
        # signed twice, or closed meanwhile: the page says how it stands
        {:error, %{code: :conflict}} -> see(conn, v)
        {:error, _} -> show(conn, 503, v, %{errors: %{"form" => "err_unavailable"}, values: p})
      end
    else
      see(conn, v)
    end
  end

  defp step(conn, v, "decline", p) do
    if Signing.gate(v, passed(conn, v)) == :sign do
      case Signing.decline(v, p["reason"], client(conn)) do
        {:error, %{code: code}} when code != :conflict ->
          show(conn, 503, v, %{errors: %{"form" => "err_unavailable"}})

        _ ->
          see(conn, v)
      end
    else
      see(conn, v)
    end
  end

  defp step(conn, v, _other, _p), do: see(conn, v)

  # the emailed code comes after the access code
  defp past(conn, v, fun),
    do: if(Signing.gate(v, passed(conn, v)) == :code, do: fun.(), else: see(conn, v))

  defp check(conn, v, what, :ok) do
    hours = v.options["session_hours"]
    value = SignTokens.session(v.signer.id, Enum.uniq([what | passed(conn, v)]), hours)

    conn
    |> put_resp_cookie(@cookie, value,
      path: conn.request_path,
      http_only: true,
      same_site: "Lax",
      secure: String.starts_with?(Mail.base(), "https:"),
      max_age: hours * 3600
    )
    |> see(v)
  end

  defp check(conn, v, _what, {:error, key}), do: show(conn, 422, v, %{errors: %{"code" => key}})

  defp passed(conn, v),
    do: SignTokens.passed(v.signer.id, fetch_cookies(conn).cookies[@cookie])

  # success of a post is a page of its own, so a reload sends nothing again
  defp see(conn, _v) do
    page = "/" <> (conn.path_info |> Enum.take(4) |> Enum.join("/"))
    conn |> put_resp_header("location", page) |> send_resp(303, "")
  end

  defp show(conn, status, v, extra) do
    state = Signing.gate(v, passed(conn, v))
    if state == :sign and conn.method == "GET", do: Signing.seen(v, "html", client(conn))
    Html.sign(conn, status, v, state, extra)
  end

  defp with_view(conn, token, fun) do
    case Signing.open(token) do
      {:ok, v} -> fun.(conn, v)
      :error -> message(conn, 404, "link")
      {:error, _} -> message(conn, 503, "err_unavailable")
    end
  end

  defp message(conn, status, key), do: Html.message(conn, status, locale(conn), key)

  # sobelow_skip ["XSS.SendResp"]
  defp pdf(conn, v, {:ok, bin}, what) do
    if conn.method == "GET", do: Signing.seen(v, what, client(conn))

    name =
      if what == "signed", do: "#{v.document.number}-signed.pdf", else: "#{v.document.number}.pdf"

    disposition = if what == "signed", do: "attachment", else: "inline"

    conn
    |> put_resp_content_type("application/pdf", nil)
    |> put_resp_header("content-disposition", ~s(#{disposition}; filename="#{name}"))
    |> put_resp_header("content-security-policy", "default-src 'none'; frame-ancestors 'self'")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> send_resp(200, bin)
  end

  defp pdf(conn, _v, {:error, _}, _what), do: message(conn, 503, "err_unavailable")

  # --- requests -----------------------------------------------------------------------------------------------------

  defp client(conn) do
    ua = conn |> get_req_header("user-agent") |> List.first()
    geo = ClientIP.geo(conn)

    %{
      ip: ClientIP.ip(conn),
      user_agent: ua,
      browser: ua && Ingest.UA.parse(ua).browser,
      country: geo && geo[:country]
    }
  end

  defp locale(conn) do
    conn
    |> get_req_header("accept-language")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.split(";") |> hd() |> String.trim()))
    |> Enum.take(10)
    |> SignText.locale()
  end

  defp parse(conn, length) do
    opts = Plug.Parsers.init(parsers: [:urlencoded, :multipart], pass: [], length: length)
    {:ok, Plug.Parsers.call(conn, opts)}
  rescue
    Plug.Parsers.RequestTooLargeError ->
      {:error, Error.new(:payload_too_large, "the request body is too large")}

    _ in [
      Plug.Parsers.UnsupportedMediaTypeError,
      Plug.Parsers.ParseError,
      Plug.Parsers.BadEncodingError,
      Plug.Conn.InvalidQueryError
    ] ->
      {:error, Error.new(:invalid_input, "the body must be a urlencoded or a multipart form")}
  end
end
