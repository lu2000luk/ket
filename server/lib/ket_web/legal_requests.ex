defmodule KetWeb.LegalRequests do
  @moduledoc """
  The public pages where a customer asks for an agreement (22 §16, #428), below `/p/v1/legal` of `KetWeb.Legal`: no key,
  no session, no JavaScript but the owner's Cap widget.

    * `GET, POST <org>/<project>/request/<slug>` (`?document=`, `?lang=`): the choice of a document and its questions.
    * `GET, POST request/<token>`: the page after sending (enter the code, send again) and the mailed link, which only
      confirms on a `POST`.
    * `GET, POST status/<token>`: the document to check, then how the request stands; `/edit` changes the answers,
      `/preview.pdf` is the document as a file, `/signed.pdf` the one signed at an e-signature service.

  Every success is a redirect. The pages are never cached or indexed and may be framed by the page's
  `protection.allowed_origins` only.
  """
  import Plug.Conn

  alias Ket.Error

  alias Ket.Legal.{
    Documents,
    Mail,
    Render,
    RequestFlow,
    RequestForm,
    RequestHtml,
    RequestPages,
    Tokens
  }

  alias KetWeb.Plugs.ClientIP

  @reads ["GET", "HEAD"]
  @base "/p/v1/legal"

  # --- asking ------------------------------------------------------------------------------------------------------

  @doc "The page of a public address."
  def page(conn, org, project, slug) do
    case RequestPages.by_path(org, project, slug) do
      {:ok, %{status: "closed"} = p} -> message(conn, 410, p, locale(conn, p), "closed")
      {:ok, p} -> ask(conn, p, RequestPages.offers(p, p.published))
      :error -> message(conn, 404, nil, "en", "not_found")
    end
  end

  defp ask(conn, p, []), do: message(conn, 503, p, locale(conn, p), "unavailable")

  defp ask(%{method: "POST"} = conn, p, offers) do
    with {:ok, conn, params} <- KetWeb.Legal.params(conn) do
      locale = RequestPages.locale(p.published, List.wrap(params["lang"]) ++ accepted(conn))
      o = Enum.find(offers, List.first(offers), &(&1.key == params["document"]))

      case RequestFlow.submit(p, o, params, client(conn), locale) do
        {:ok, r} ->
          see(conn, "#{@base}/request/#{Tokens.sign("request", [r.id])}")

        {:invalid, errors} ->
          show_form(conn, 422, p, offers, o, locale, %{values: params, errors: errors})

        {:error, e} ->
          refuse(conn, e, p, locale)
      end
    end
  end

  defp ask(conn, p, offers) do
    locale = locale(conn, p)
    chosen = Enum.find(offers, &(&1.key == conn.query_params["document"]))

    case {offers, chosen} do
      {[_, _ | _], nil} ->
        v = view(conn, p, locale)
        respond(conn, 200, v, RequestHtml.pick(v, offers))

      _ ->
        show_form(conn, 200, p, offers, chosen || hd(offers), locale, %{})
    end
  end

  defp show_form(conn, status, p, offers, o, locale, x) do
    v = view(conn, p, locale, o)
    captcha = RequestPages.captcha(p)
    # who corrects a mistake has filled the form in already: a new token of the same age
    min = p.published["protection"]["min_fill_s"]
    age = if x[:errors], do: min, else: 0
    others = if length(offers) > 1, do: "#{conn.request_path}?lang=#{locale}"

    x =
      Map.merge(x, %{token: Tokens.form(p.id, p.version, age), captcha: captcha, others: others})

    respond(conn, status, v, RequestHtml.form(v, o, x), captcha)
  end

  # --- the mailbox -------------------------------------------------------------------------------------------------

  @doc "The page after sending, or the mailed link."
  def request(conn, token) do
    with :error <- RequestFlow.by_token("request", token),
         {:ok, r} <- RequestFlow.by_token("verify", token) do
      link(conn, r)
    else
      {:ok, r} -> sent(conn, r)
      :error -> message(conn, 404, nil, "en", "dead_link")
    end
  end

  defp sent(%{method: "POST"} = conn, r) do
    with {:ok, conn, params} <- KetWeb.Legal.params(conn), do: step(conn, r, params)
  end

  defp sent(conn, r), do: show_sent(conn, 200, r, %{})

  defp step(conn, r, %{"step" => "code"} = params) do
    case RequestFlow.code(r, params["code"]) do
      {:ok, r} -> see(conn, status_path(r))
      {:error, _} -> show_sent(conn, 422, r, %{error: true})
    end
  end

  defp step(conn, r, _params) do
    RequestFlow.resend(r)
    show_sent(conn, 200, r, %{resent: true})
  end

  defp show_sent(conn, status, r, x) do
    v = view(conn, RequestPages.of(r), r.locale)
    respond(conn, status, v, RequestHtml.sent(v, x))
  end

  defp link(conn, r) do
    cond do
      r.verified_at == nil and not RequestFlow.live?(r) ->
        message(conn, 404, RequestPages.of(r), r.locale, "dead_link")

      r.status != "unverified" ->
        see(conn, status_path(r))

      conn.method == "POST" ->
        # confirmed twice at one moment: the status page is right for both
        RequestFlow.verify(r)
        see(conn, status_path(r))

      true ->
        with_offer(conn, r, fn p, o ->
          v = view(conn, p, r.locale)
          respond(conn, 200, v, RequestHtml.verify(v, o))
        end)
    end
  end

  defp status_path(r), do: "#{@base}/status/#{Tokens.sign("status", [r.id])}"

  # --- the status --------------------------------------------------------------------------------------------------

  @doc "The status page and what is below it (`edit`, `preview.pdf`, `signed.pdf`, nil); `:error` for a token that is none."
  def status(conn, token, what) do
    case RequestFlow.by_token("status", token) do
      {:ok, %{status: s} = r} when s in ~w(unverified spam) ->
        message(conn, 404, RequestPages.of(r), r.locale, "dead_link")

      {:ok, r} ->
        with_offer(conn, r, &status(conn, conn.method, what, r, &1, &2))

      :error ->
        :error
    end
  end

  defp status(conn, "POST", nil, r, p, _o) do
    case RequestFlow.confirm(r) do
      {:ok, r} -> see(conn, signature(r) || status_path(r))
      {:error, %{code: :conflict}} -> see(conn, status_path(r))
      {:error, e} -> refuse(conn, e, p, r.locale)
    end
  end

  defp status(conn, m, nil, r, p, o) when m in @reads do
    v = view(conn, p, r.locale)

    preview =
      with "verified" <- r.status,
           {:ok, %{missing: missing} = filled} <- RequestFlow.preview(r, p, o),
           # what the owner still has to fill in is not for customers
           [] <- missing do
        filled
      else
        _ -> nil
      end

    sign = RequestFlow.sign_url(r)
    service = RequestFlow.service(r)

    x = %{
      path: status_path(r),
      preview: preview,
      sign: sign,
      service: service,
      download: r.status == "signed" && signed_url(r, service),
      number: number(r),
      again: if(p.status == "published" and p.deleted_at == nil, do: RequestPages.path(p))
    }

    respond(conn, 200, v, RequestHtml.status(v, r, o, x))
  end

  defp status(conn, "POST", "edit", %{status: "verified"} = r, p, o) do
    with {:ok, conn, params} <- KetWeb.Legal.params(conn) do
      case RequestFlow.edit(r, p, o, params) do
        {:ok, r} -> see(conn, status_path(r))
        {:invalid, errors} -> show_edit(conn, 422, r, p, o, %{values: params, errors: errors})
        {:error, %{code: :conflict}} -> see(conn, status_path(r))
        {:error, e} -> refuse(conn, e, p, r.locale)
      end
    end
  end

  defp status(conn, _m, "edit", %{status: "verified"} = r, p, o),
    do: show_edit(conn, 200, r, p, o, %{values: RequestForm.values(r.body)})

  defp status(conn, m, "preview.pdf", %{status: "verified"} = r, p, o) when m in @reads do
    with {:ok, %{missing: []} = d} <- RequestFlow.preview(r, p, o),
         {:ok, out} <-
           Render.pdf(d.markdown, %{
             title: d.title,
             lang: d.locale,
             paper: d.settings.paper,
             footer: "DRAFT"
           }) do
      pdf(conn, out.pdf, ~s(inline; filename="draft.pdf"))
    else
      {:error, e} -> refuse(conn, e, p, r.locale)
      _ -> see(conn, status_path(r))
    end
  end

  # signed here, the signature page has the file, after its own check
  defp status(conn, m, "signed.pdf", %{status: "signed"} = r, p, _o) when m in @reads do
    with service when service != nil <- RequestFlow.service(r),
         {:ok, bin} <- RequestFlow.signed_pdf(r) do
      pdf(conn, bin, ~s(attachment; filename="#{number(r) || "document"}-signed.pdf"))
    else
      {:error, e} -> refuse(conn, e, p, r.locale)
      nil -> see(conn, status_path(r))
    end
  end

  # it went on meanwhile
  defp status(conn, _m, _what, r, _p, _o), do: see(conn, status_path(r))

  defp show_edit(conn, status, r, p, o, x) do
    v = view(conn, p, r.locale)
    respond(conn, status, v, RequestHtml.form(v, o, Map.put(x, :email, r.body["email"])))
  end

  defp signed_url(r, nil), do: RequestFlow.party_url(r) <> "/signed.pdf"
  defp signed_url(r, _service), do: status_path(r) <> "/signed.pdf"

  defp signature(r), do: with(:signed <- RequestFlow.sign_url(r), do: nil)

  defp number(%{document_id: id, status: s} = r) when is_binary(id) and s in ~w(signing signed) do
    case Documents.get(r.project_id, id) do
      {:ok, d} -> d.number
      _ -> nil
    end
  end

  defp number(_), do: nil

  # a template deleted since: nothing can be shown, a member still can decide
  defp with_offer(conn, r, fun) do
    case RequestFlow.offer(r) do
      {:ok, p, o} -> fun.(p, o)
      {:error, _} -> message(conn, 503, RequestPages.of(r), r.locale, "unavailable")
    end
  end

  # --- answers -----------------------------------------------------------------------------------------------------

  defp client(conn) do
    geo = ClientIP.geo(conn)

    %{
      ip: ClientIP.ip(conn),
      user_agent: conn |> get_req_header("user-agent") |> List.first(),
      country: geo && geo[:country]
    }
  end

  defp locale(conn, p),
    do: RequestPages.locale(p.published, List.wrap(conn.query_params["lang"]) ++ accepted(conn))

  defp accepted(conn) do
    conn
    |> get_req_header("accept-language")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&(&1 |> String.split(";") |> hd() |> String.trim()))
    |> Enum.take(10)
  end

  defp view(conn, p, locale, o \\ nil) do
    form = p.published
    more = if o, do: "&document=#{URI.encode_www_form(o.key)}", else: ""

    %{
      form: form,
      locale: locale,
      company: Mail.company(p.project_id),
      nonce: Base.encode64(:crypto.strong_rand_bytes(16)),
      langs: for(l <- form["locales"], do: {l, "#{conn.request_path}?lang=#{l}#{more}"})
    }
  end

  defp see(conn, to), do: conn |> put_resp_header("location", to) |> send_resp(303, "")

  defp message(conn, status, nil, locale, key) do
    v = %{
      form: %{"content" => %{}, "theme" => %{}, "protection" => %{"allowed_origins" => []}},
      locale: locale,
      company: "",
      nonce: Base.encode64(:crypto.strong_rand_bytes(16)),
      langs: []
    }

    respond(conn, status, v, RequestHtml.message(v, key))
  end

  defp message(conn, status, p, locale, key) do
    v = view(conn, p, locale)
    respond(conn, status, v, RequestHtml.message(v, key))
  end

  defp refuse(conn, %Error{} = e, p, locale) do
    conn =
      if s = e.details[:retry_after], do: put_resp_header(conn, "retry-after", "#{s}"), else: conn

    key =
      case e.code do
        :rate_limited -> "rate_limited"
        :gone -> "closed"
        _ -> "unavailable"
      end

    message(conn, if(key == "unavailable", do: 503, else: e.status), p, locale, key)
  end

  # every value in a page is escaped by Ket.Legal.RequestHtml and Ket.Legal.Page
  # sobelow_skip ["XSS.SendResp"]
  defp respond(conn, status, v, body, captcha \\ nil) do
    ancestors =
      case v.form["protection"]["allowed_origins"] do
        [_ | _] = origins -> Enum.join(origins, " ")
        _ -> "'none'"
      end

    csp =
      "default-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors #{ancestors}; " <>
        "img-src 'self' data:; style-src 'nonce-#{v.nonce}'" <> cap(captcha, v.nonce)

    conn
    |> put_resp_header("content-security-policy", csp)
    # a token is in the address; `no-referrer` would make the Origin of a post `null`
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header("x-robots-tag", "noindex")
    |> put_resp_header("content-language", v.locale)
    |> put_resp_content_type("text/html")
    |> send_resp(status, if(conn.method == "HEAD", do: "", else: body))
  end

  defp cap(nil, _nonce), do: ""

  defp cap(c, nonce) do
    %{scheme: scheme, authority: authority} = URI.parse(c.script)
    cap = "#{scheme}://#{authority}"

    "; script-src 'nonce-#{nonce}' #{cap} blob: 'wasm-unsafe-eval'; connect-src #{cap}; worker-src blob:"
  end

  # sobelow_skip ["XSS.SendResp"]
  # a PDF of this install, with nosniff
  defp pdf(conn, bin, disposition) do
    conn
    |> put_resp_content_type("application/pdf", nil)
    |> put_resp_header("content-disposition", disposition)
    |> put_resp_header("content-security-policy", "default-src 'none'; frame-ancestors 'none'")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> send_resp(200, bin)
  end
end
