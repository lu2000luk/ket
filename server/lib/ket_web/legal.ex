defmodule KetWeb.Legal do
  @moduledoc """
  The public side of legal documents (22 §13), under `/p/v1/legal`: no key, no session, no JavaScript.

    * `GET <org>/<project>/<slug>`: the published document (`?lang=`, else `Accept-Language`), with its versions and
      changelog; the same path with `.md`, `.json` (text, HTML, versions, for sites that show it themselves) or `.pdf`
      (byte for byte what `legal_documents.download` gives). `…/<slug>/v/<n>` (and the endings): any version that was
      ever published.
    * `GET, POST <org>/<project>/<slug>/subscribe` on a sub-processor document: sign up for change notices.
    * `GET, POST subscription/<token>`, `unsubscribe/<token>`, `objection/<token>`: the links of the mails. `GET` only
      asks: mail scanners open links.
    * `<org>/<project>/request/<slug>`, `request/<token>` and `status/<token>` (22 §16): `KetWeb.LegalRequests`.

  Documents answer CORS for every origin (they are public) and may be framed by `legal_settings.page.allowed_origins`
  (every site when empty); the forms are never framed. Reads and unsubscribing have a rate limit per address of
  their own (`KET_LEGAL_PAGES_PER_SECOND`), so other sites can show a document; the other posts share the strict one of
  the data request forms.

  `verify` below this prefix is `KetWeb.LegalPages`.
  """
  import Plug.Conn

  alias Ket.DataRequests.Limits
  alias Ket.{Error, Tenancy}
  alias Ket.Ingest.RateLimit
  alias Ket.Legal.{Documents, Mail, Markdown, Page, Publishing, Requests, Subscribers}
  alias KetWeb.LegalRequests
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @reads ["GET", "HEAD"]
  @formats %{".md" => :md, ".json" => :json, ".pdf" => :pdf}
  @max_body 65_536

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(conn, path) do
    conn =
      conn
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header("cache-control", "no-store")
      |> fetch_query_params()

    case allowed(conn, path) do
      :ok -> route(conn, conn.method, path)
      {:error, e} -> refuse(conn, e)
    end
  end

  # mailbox providers post one-click unsubscribes of many people from few addresses
  defp allowed(%{method: m} = conn, path) when m in @reads or hd(path) == "unsubscribe" do
    ip = conn |> ClientIP.ip() |> RateLimit.ip_bucket()
    rate = Application.get_env(:ket, :boot, [])[:legal_pages_per_second] || 20

    with {:error, s} <- RateLimit.check_bucket({:legal_pages, ip}, 1, {rate, rate * 10}),
         do: {:error, Error.new(:rate_limited, "too many requests", %{retry_after: s})}
  end

  defp allowed(conn, _path), do: Limits.burst(ClientIP.ip(conn))

  defp route(conn, m, ["subscription", token]) when m in ["GET", "HEAD", "POST"],
    do: subscription(conn, m, "confirm", token)

  defp route(conn, m, ["unsubscribe", token]) when m in ["GET", "HEAD", "POST"],
    do: subscription(conn, m, "unsubscribe", token)

  defp route(conn, m, ["objection", token]) when m in ["GET", "HEAD", "POST"],
    do: objection(conn, m, token)

  defp route(conn, m, ["request", token]) when m in ["GET", "HEAD", "POST"],
    do: LegalRequests.request(conn, token)

  defp route(conn, m, ["status", token]) when m in ["GET", "HEAD", "POST"],
    do: with(:error <- LegalRequests.status(conn, token, nil), do: dead_link(conn, nil))

  # an organization may be called `status` too: then the token is none
  defp route(conn, m, ["status", token, what])
       when m in ["GET", "HEAD", "POST"] and what in ["edit", "preview.pdf", "signed.pdf"],
       do:
         with(
           :error <- LegalRequests.status(conn, token, what),
           do: published(conn, m, "status", token, what)
         )

  defp route(conn, m, [org, project, "request", slug])
       when m in ["GET", "HEAD", "POST"] and slug != "subscribe",
       do: LegalRequests.page(conn, org, project, slug)

  defp route(conn, m, [org, project, slug, "subscribe"]) when m in ["GET", "HEAD", "POST"] do
    case find(org, project, slug) do
      {:ok, [%{type: "subprocessors"} | _] = docs} -> subscribe(conn, m, pick(conn, docs))
      _ -> not_found(conn)
    end
  end

  defp route(conn, m, [org, project, last]) when m in @reads,
    do: published(conn, m, org, project, last)

  defp route(conn, m, [org, project, slug, "v", last]) when m in @reads do
    {n, format} = split(last)

    with {n, ""} when n > 0 and n < 1_000_000 <- Integer.parse(n),
         {:ok, docs} <- find(org, project, slug) do
      show(conn, docs, n, format)
    else
      _ -> not_found(conn, format)
    end
  end

  defp route(conn, m, _path) when m in @reads, do: not_found(conn)

  defp route(conn, m, _path),
    do: Problem.send(conn, Error.new(:method_not_allowed, "this path takes no #{m} request"))

  defp published(conn, m, org, project, last) when m in @reads do
    {slug, format} = split(last)

    case find(org, project, slug) do
      {:ok, docs} -> show(conn, docs, nil, format)
      _ -> not_found(conn, format)
    end
  end

  defp published(conn, _m, _org, _project, _last), do: dead_link(conn, nil)

  # --- documents ----------------------------------------------------------------------------------------------------

  defp split(name) do
    ext = Path.extname(name)
    if f = @formats[ext], do: {String.replace_suffix(name, ext, ""), f}, else: {name, :html}
  end

  defp find(org, project, slug) do
    with %{id: org_id} <- Tenancy.get_org_by_slug(org),
         %{id: project_id} <- Tenancy.get_project_by_slug(org_id, project),
         [_ | _] = docs <- Publishing.at(project_id, slug),
         do: {:ok, docs},
         else: (_ -> :error)
  end

  # `?lang=`, then Accept-Language in its order, then the project's default (first)
  defp pick(conn, [first | _] = docs) do
    accept =
      conn
      |> get_req_header("accept-language")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&(&1 |> String.split(";") |> hd() |> String.trim()))
      |> Enum.take(10)

    wanted = Enum.filter(List.wrap(conn.query_params["lang"]) ++ accept, &is_binary/1)
    language = &(&1 |> String.split("-") |> hd() |> String.downcase())

    Enum.find_value(wanted, first, fn w ->
      Enum.find(docs, &(String.downcase(&1.locale) == String.downcase(w))) ||
        Enum.find(docs, &(language.(&1.locale) == language.(w)))
    end)
  end

  defp show(conn, docs, n, format) do
    d = pick(conn, docs)
    versions = Publishing.versions(d)
    conn = put_resp_header(conn, "vary", "accept-language")

    case Enum.find(versions, &(&1.version == (n || d.published_version))) do
      nil -> not_found(conn, format)
      v -> answer(conn, format, d, v, versions, docs)
    end
  end

  defp answer(conn, :pdf, d, v, _versions, _docs) do
    # opening the file key may ask the key service; the hash of the bytes is known without it
    with nil <- unchanged(conn, v.sha256),
         {:ok, v} <- Documents.version(d, v.version),
         {:ok, pdf} <- Documents.pdf(v) do
      name = ~s(inline; filename="#{d.slug}-v#{v.version}.pdf")

      conn
      |> put_resp_header("content-disposition", name)
      |> public("application/pdf", v.sha256, pdf)
    else
      %Plug.Conn{} = conn -> conn
      {:error, e} -> refuse(conn, e)
    end
  end

  defp answer(conn, :md, _d, v, _versions, _docs),
    do: public(conn, "text/markdown", etag(v.public_markdown), v.public_markdown)

  defp answer(conn, :json, d, v, versions, docs) do
    body = Jason.encode!(json(d, v, versions, docs))
    public(conn, "application/json", etag(body), body)
  end

  defp answer(conn, :html, d, v, versions, docs) do
    settings = Documents.settings(d.project_id)
    path = Publishing.path(d)
    query = if match?([_], docs), do: "", else: "?lang=#{d.locale}"

    view = %{
      title: d.title,
      locale: d.locale,
      markdown: v.public_markdown,
      version: v.version,
      published_at: v.published_at,
      current: d.published_version,
      effective_at: if(v.version == d.published_version, do: coming(d, v)),
      notice: v.notice,
      path: path,
      query: query,
      url: Publishing.url(d) <> query,
      locales: for(x <- docs, do: {x.locale, "#{path}?lang=#{x.locale}"}),
      log: versions,
      subscribe:
        if(d.type == "subprocessors" and subscriptions?(settings),
          do: path <> "/subscribe" <> query
        )
    }

    # the nonce is new in every answer, so the tag is of the page without it
    tag =
      view |> Page.document(opts(settings.page, d.locale, "")) |> IO.iodata_to_binary() |> etag()

    nonce = nonce()

    case unchanged(conn, tag) do
      nil ->
        html(
          conn,
          200,
          Page.document(view, opts(settings.page, d.locale, nonce)),
          d.locale,
          nonce,
          ancestors(settings.page),
          [
            {"etag", ~s("#{tag}")},
            {"cache-control", "no-cache"}
          ]
        )

      conn ->
        conn
    end
  end

  # the day a change takes effect while it has not come
  defp coming(d, v) do
    day =
      with(
        %{"effective_at" => s} <- v.notice,
        {:ok, day} <- Date.from_iso8601(s),
        do: day,
        else: (_ -> d.effective_at)
      )

    if day && Date.compare(day, Date.utc_today()) == :gt, do: day
  end

  defp json(d, v, versions, docs) do
    base = Publishing.url(d)

    %{
      title: d.title,
      type: d.type,
      locale: d.locale,
      locales: Enum.map(docs, & &1.locale),
      version: v.version,
      current_version: d.published_version,
      published_at: v.published_at,
      effective_at: coming(d, v) || d.effective_at,
      sha256: v.sha256,
      url: base,
      markdown: v.public_markdown,
      html: v.public_markdown |> Markdown.blocks() |> Markdown.html(),
      subprocessors: subprocessors(d, v),
      versions:
        for x <- versions do
          %{
            version: x.version,
            published_at: x.published_at,
            note: x.note,
            changes: (x.notice || %{})["changes"] || [],
            url: "#{base}/v/#{x.version}"
          }
        end
    }
  end

  # the list as data; other documents hold facts that are not in their text
  defp subprocessors(%{type: "subprocessors"}, %{facts: %{} = f}) do
    for e <- (f["subprocessors"] || []) ++ (f["infrastructure"] || []),
        do: Map.take(e, ~w(name purpose data location country safeguard dpa_url since))
  end

  defp subprocessors(_, _), do: nil

  # --- the forms ----------------------------------------------------------------------------------------------------

  defp subscriptions?(settings), do: Map.get(settings.page, "subscriptions", true)

  defp subscribe(conn, m, d) do
    settings = Documents.settings(d.project_id)

    cond do
      not subscriptions?(settings) -> not_found(conn)
      m in @reads -> form(conn, 200, d.project_id, d.locale, "subscribe", %{})
      true -> subscribe_post(conn, d)
    end
  end

  defp subscribe_post(conn, d) do
    with {:ok, conn, p} <- params(conn) do
      case {p["website"], Mail.ready(d.env_id)} do
        # a robot is told the same as everybody
        {w, _} when is_binary(w) and w != "" ->
          message(conn, 200, d.project_id, d.locale, "subscribed")

        {_, :ok} ->
          d.project_id |> Subscribers.subscribe(p["email"], d.locale) |> subscribed(conn, d, p)

        {_, {:error, _}} ->
          refuse(conn, Error.new(:unavailable, "no mail"), d)
      end
    end
  end

  defp subscribed(:ok, conn, d, _p), do: message(conn, 200, d.project_id, d.locale, "subscribed")

  defp subscribed({:error, %{code: :invalid_input}}, conn, d, p) do
    view = %{params: p, error: "email_invalid"}
    form(conn, 422, d.project_id, d.locale, "subscribe", view)
  end

  defp subscribed({:error, e}, conn, d, _p), do: refuse(conn, e, d)

  defp subscription(conn, m, kind, token) do
    case Subscribers.by_token(kind, token) do
      {:ok, s} ->
        values = %{"email" => s.email, "company" => Mail.company(s.project_id)}
        done = %{"confirm" => "confirmed", "unsubscribe" => "unsubscribed"}[kind]

        cond do
          s.status == done -> message(conn, 200, s.project_id, s.locale, done, values)
          # confirming what was unsubscribed: ask again on the page
          s.status == "unsubscribed" -> dead_link(conn, s)
          m == "POST" -> act(conn, kind, s, done, values)
          true -> form(conn, 200, s.project_id, s.locale, kind, %{values: values})
        end

      :error ->
        dead_link(conn, nil)
    end
  end

  defp act(conn, kind, s, done, values) do
    result = if kind == "confirm", do: Subscribers.confirm(s), else: Subscribers.unsubscribe(s)

    case result do
      {:ok, _} -> message(conn, 200, s.project_id, s.locale, done, values)
      {:error, _} -> refuse(conn, Error.new(:unavailable, "try again"), s)
    end
  end

  defp objection(conn, m, token) do
    case Requests.by_token(token, Date.utc_today()) do
      {:ok, %{document: d, state: state} = link} ->
        company = Documents.settings(d.project_id).company

        values = %{
          "company" => Mail.company(d.project_id),
          "date" => link.version.notice["effective_at"],
          "contact" => company["privacy_email"] || company["email"]
        }

        case {state, m} do
          {"sent", _} -> message(conn, 200, d.project_id, d.locale, "objected", values)
          {"closed", _} -> message(conn, 410, d.project_id, d.locale, "objection_closed", values)
          {"open", "POST"} -> object(conn, link, token, values)
          _ -> form(conn, 200, d.project_id, d.locale, "objection", %{values: values})
        end

      :error ->
        dead_link(conn, nil)
    end
  end

  defp object(conn, %{document: d} = link, token, values) do
    with {:ok, conn, p} <- params(conn) do
      case Requests.object(link, token, p) do
        {:ok, _} ->
          message(conn, 200, d.project_id, d.locale, "objected", values)

        # the same form sent twice
        {:error, %{code: :conflict}} ->
          message(conn, 200, d.project_id, d.locale, "objected", values)

        {:error, %{code: :invalid_input}} ->
          form(conn, 422, d.project_id, d.locale, "objection", %{
            values: values,
            params: p,
            error: "objection_reason_missing"
          })

        {:error, e} ->
          refuse(conn, e, d)
      end
    end
  end

  @doc false
  # `{:ok, conn, texts}` of a urlencoded form, or the conn with the refusal sent
  def params(conn) do
    opts = Plug.Parsers.init(parsers: [:urlencoded], pass: ["*/*"], length: @max_body)
    conn = Plug.Parsers.call(conn, opts)
    # only texts: `text[a]=b` is no answer
    {:ok, conn, conn.body_params |> Map.reject(fn {_, v} -> not is_binary(v) end)}
  rescue
    _ in [
      Plug.Parsers.RequestTooLargeError,
      Plug.Parsers.BadEncodingError,
      Plug.Conn.InvalidQueryError
    ] ->
      Problem.send(
        conn,
        Error.new(:invalid_input, "the body must be a urlencoded form of at most 64 KiB")
      )
  end

  # --- answers ------------------------------------------------------------------------------------------------------

  defp opts(page, locale, nonce), do: %{page: page, locale: locale, nonce: nonce}
  defp nonce, do: Base.encode64(:crypto.strong_rand_bytes(16))

  defp etag(body),
    do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower) |> binary_part(0, 32)

  # the 304 when the client has `tag`, else nil
  defp unchanged(conn, tag) do
    if ~s("#{tag}") in get_req_header(conn, "if-none-match"),
      do:
        conn
        |> put_resp_header("etag", ~s("#{tag}"))
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(304, "")
  end

  # text, data and files of a published document, for any site
  # sobelow_skip ["XSS.SendResp", "XSS.ContentType"]
  # a fixed content type that is never HTML, with nosniff
  defp public(conn, type, tag, body) do
    conn = put_resp_header(conn, "access-control-allow-origin", "*")

    unchanged(conn, tag) ||
      conn
      |> put_resp_header("etag", ~s("#{tag}"))
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("cross-origin-resource-policy", "cross-origin")
      |> put_resp_content_type(type)
      |> send_resp(200, body)
  end

  defp ancestors(page) do
    case page["allowed_origins"] do
      [_ | _] = origins -> Enum.join(origins, " ")
      _ -> "*"
    end
  end

  # every value in a page is escaped by Ket.Legal.Page
  # sobelow_skip ["XSS.SendResp"]
  defp html(conn, status, body, locale, nonce, ancestors, headers \\ []) do
    csp =
      "default-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors #{ancestors}; img-src 'self' data:; " <>
        "style-src 'nonce-#{nonce}'"

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_resp_header(conn, k, v) end)
    |> put_resp_header("content-security-policy", csp)
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header("content-language", locale)
    |> put_resp_content_type("text/html")
    |> send_resp(status, body)
  end

  # `status` is a number of this module
  # sobelow_skip ["XSS.HTML"]
  defp form(conn, status, project_id, locale, kind, v) do
    {locale, nonce} = {locale || "en", nonce()}
    page = Documents.settings(project_id).page
    html(conn, status, Page.form(kind, v, opts(page, locale, nonce)), locale, nonce, "'none'")
  end

  # as `form/6`
  # sobelow_skip ["XSS.HTML"]
  defp message(conn, status, project_id, locale, key, values \\ %{}) do
    {locale, nonce} = {locale || "en", nonce()}
    page = if project_id, do: Documents.settings(project_id).page, else: %{}

    html(
      conn,
      status,
      Page.message(key, values, opts(page, locale, nonce)),
      locale,
      nonce,
      "'none'"
    )
  end

  defp dead_link(conn, row),
    do: message(conn, 404, row && row.project_id, row && row.locale, "dead_link")

  defp not_found(conn, format \\ :html)
  defp not_found(conn, :html), do: message(conn, 404, nil, "en", "not_found")

  defp not_found(conn, _data),
    do:
      Problem.send(conn, Error.new(:not_found, "there is no published document at this address"))

  defp refuse(conn, e, row \\ nil) do
    conn =
      if s = e.details[:retry_after], do: put_resp_header(conn, "retry-after", "#{s}"), else: conn

    key = if e.code == :rate_limited, do: "rate_limited", else: "unavailable"
    message(conn, e.status, row && row.project_id, row && row.locale, key)
  end
end
