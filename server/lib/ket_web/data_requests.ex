defmodule KetWeb.DataRequests do
  @moduledoc """
  The public side of data request forms (14 §16-§18, #274, #275), under `/p/v1/dsr`, no key and no session. Pages work
  without JavaScript; the same addresses answer JSON to a client that does not ask for HTML (`Accept`).

    * `GET <org>/<project>/<slug>`: the hosted form (`?lang=`, `?type=` preselects), which posts to itself (`step`
      `submit`, `verify`, `resend`) and answers every success with a redirect.
    * `GET <org>/<project>/<slug>.json`: the published form in the wanted language (`?lang=`, `Accept-Language`), with
      an ETag. The headers `ket-form-token` (sent back as `form_token`) and `ket-form-jurisdiction` (preselect it)
      change per request. `?html=1` adds what the widget shows: the form's HTML and CSS. 404 for an unknown form, 410
      with the closing text for a closed one.
    * `POST <org>/<project>/<slug>/submit`: JSON, urlencoded or multipart (uploads as `files[<field key>]`). Answers
      202 `{status, submission, verify, status_url, message}`, the same whoever the person is.
    * `POST …/<slug>/verify` `{submission, code}` and `POST …/<slug>/resend` `{submission}`: the emailed code.
    * `GET verify/<token>` asks, `POST verify/<token>` confirms: mail scanners open links.
    * `GET status/<token>` (`.json`), `POST status/<token>/reply` `{text}` (or multipart with `files[<key>]`).
    * `GET download/<token>` asks for the code, `POST download/<token>` `{code}`: `{url, expires_at}` of the export.
    * `GET widget.js`, `GET page.js`: the scripts (`Ket.DataRequests.Assets`).

  The form paths answer CORS for the form's `protection.allowed_origins` and refuse any other foreign origin.
  """
  import Plug.Conn

  alias Ket.DataRequests.{Captcha, Definition, Forms, Markdown, Page, Submissions}
  alias Ket.Error
  alias KetWeb.DataRequests.Html
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @json_overhead 65_536
  @multipart_overhead 1_048_576
  @actions ~w(submit verify resend)
  @reads ["GET", "HEAD"]

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(%{method: m} = conn, [name]) when name in ["widget.js", "page.js"] and m in @reads,
    do: Html.script(conn, name)

  def call(conn, path) do
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    case Submissions.burst(ClientIP.ip(conn)) do
      :ok -> route(conn, conn.method, path)
      {:error, e} -> if html?(conn), do: refuse(conn, e), else: Problem.send(conn, e)
    end
  end

  defp html?(conn), do: conn |> get_req_header("accept") |> Enum.any?(&(&1 =~ "text/html"))

  defp route(conn, m, ["verify", token]) when m in @reads do
    case Submissions.by_verify(token) do
      {:ok, %{status: "unverified"} = s} ->
        Html.send(conn, 200, Forms.of(s), s.locale, {:verify, %{type: s.request_type}})

      {:ok, s} ->
        see(conn, status_path(s))

      {:error, _} ->
        dead_link(conn)
    end
  end

  defp route(conn, "POST", ["verify", token]) do
    result = Submissions.verify(token)

    case {html?(conn), result} do
      {true, {:ok, s}} -> see(conn, status_path(s) <> "?new=1")
      {true, _} -> dead_link(conn)
      _ -> verified(conn, result)
    end
  end

  defp route(conn, m, ["download", token]) when m in @reads do
    case Submissions.by_download(token) do
      {:ok, s} -> Html.send(conn, 200, Forms.of(s), s.locale, {:download, %{}})
      {:error, _} -> dead_link(conn)
    end
  end

  defp route(conn, "POST", ["download", token]) do
    case parse(conn, @json_overhead) do
      {:ok, conn} ->
        client = %{ip: ClientIP.ip(conn), user_agent: user_agent(conn)}
        result = Submissions.download(token, conn.body_params["code"], client)
        if html?(conn), do: downloaded(conn, token, result), else: answer(conn, result)

      {:error, e} ->
        Problem.send(conn, e)
    end
  end

  defp route(conn, "POST", ["status", token, "reply"]) do
    case Submissions.by_status(token) do
      {:ok, s} -> reply(conn, s, token)
      {:error, e} -> if html?(conn), do: dead_link(conn), else: Problem.send(conn, e)
    end
  end

  defp route(conn, m, ["status", name]) when m in @reads do
    json? = String.ends_with?(name, ".json")

    case Submissions.by_status(String.replace_suffix(name, ".json", "")) do
      {:ok, s} when json? -> json(conn, 200, Submissions.public(s))
      {:ok, s} -> status_page(conn, 200, s, name, %{})
      {:error, e} when json? -> Problem.send(conn, e)
      _ -> dead_link(conn)
    end
  end

  defp route(conn, m, [org, project, last]) when m in ["GET", "HEAD", "OPTIONS"] do
    if String.ends_with?(last, ".json"),
      do: with_form(conn, org, project, String.replace_suffix(last, ".json", ""), &definition/2),
      else: with_form(conn, org, project, last, &form_page/2, &refuse/2)
  end

  defp route(conn, "POST", [org, project, slug]),
    do: with_form(conn, org, project, slug, &form_post/2, &refuse/2)

  defp route(conn, m, [org, project, slug, action])
       when m in ["POST", "OPTIONS"] and action in @actions,
       do: with_form(conn, org, project, slug, &act(&1, &2, action))

  defp route(conn, m, _path) when m in @reads,
    do: refuse(conn, Error.new(:not_found, "not found"))

  defp route(conn, _m, _path),
    do:
      Problem.send(
        conn,
        Error.new(:method_not_allowed, "this path takes no #{conn.method} request")
      )

  # -- pages

  # success of a post: the result is a page of its own, so a reload sends nothing again
  defp see(conn, location),
    do: conn |> put_resp_header("location", location) |> send_resp(303, "")

  defp status_path(s), do: "/p/v1/dsr/status/" <> Submissions.status_token(s)

  # a page for somebody without a form: no such form, a dead link, too many requests
  defp refuse(conn, e) do
    key =
      case e.code do
        :rate_limited -> "error.rate_limited"
        :not_found -> "error.not_found"
        _ -> "error.unavailable"
      end

    conn =
      if s = e.details[:retry_after], do: put_resp_header(conn, "retry-after", "#{s}"), else: conn

    Html.send(conn, e.status, nil, "en", {:message, key})
  end

  defp dead_link(conn), do: Html.send(conn, 404, nil, "en", {:message, "error.link"})

  defp form_page(conn, f) do
    conn = fetch_query_params(conn)
    q = conn.query_params
    locale = Definition.locale(f, wanted(conn))
    step = %{submission: q["submission"], notice: q["again"]}

    case {f.status, q["step"]} do
      # who submitted before it closed can still confirm
      {_, "sent"} -> Html.send(conn, 200, f, locale, {:sent, step})
      {_, "code"} -> Html.send(conn, 200, f, locale, {:code, step})
      {"closed", _} -> Html.send(conn, 410, f, locale, {:message, "closed_md"})
      _ -> blank_form(conn, f, locale, q)
    end
  end

  defp blank_form(conn, f, locale, q) do
    if f.verification["user_token"] == "required",
      do: Html.send(conn, 200, f, locale, {:message, "sign_in"}),
      else: Html.send(conn, 200, f, locale, form_view(conn, f, %{type: q["type"]}))
  end

  defp form_view(conn, f, v) do
    captcha = Captcha.public(f)

    asked? = captcha && (captcha.mode == "always" or is_map_key(v[:errors] || %{}, "captcha"))

    {:form,
     Map.merge(
       %{
         token: Submissions.form_token(f),
         suggest: Submissions.suggest(f, ClientIP.region(conn)),
         captcha: if(asked?, do: captcha)
       },
       v
     )}
  end

  defp form_post(conn, f) do
    case parse(conn, size(f)) do
      {:ok, conn} -> step(conn, f, conn.body_params["step"], conn.body_params)
      {:error, e} -> form_again(conn, f, %{}, e)
    end
  end

  defp step(conn, f, "verify", p) do
    with id when is_binary(id) <- p["submission"],
         true <- Submissions.of_form?(id, f),
         {:ok, s} <- Submissions.verify_code(id, p["code"]) do
      see(conn, status_path(s) <> "?new=1")
    else
      _ ->
        view = {:code, %{submission: p["submission"], errors: %{"code" => "code"}}}
        Html.send(conn, 400, f, locale(conn, f, p), view)
    end
  end

  defp step(conn, f, "resend", p) do
    id = p["submission"]
    if Submissions.of_form?(id, f), do: Submissions.resend(id)
    back = if p["back"] == "code", do: "code", else: "sent"
    see(conn, query(conn, f, p, step: back, submission: to_text(id), again: 1))
  end

  defp step(conn, %{status: "closed"} = f, _submit, p),
    do: Html.send(conn, 410, f, locale(conn, f, p), {:message, "closed_md"})

  defp step(conn, f, _submit, p) do
    with {:ok, files} <- uploads(p["files"]),
         {:ok, s, next} <- Submissions.submit(f, input(conn, p, files), client(conn, p)) do
      case next do
        nil -> see(conn, status_path(s) <> "?new=1")
        "code" -> see(conn, query(conn, f, p, step: "code", submission: s.id))
        _ -> see(conn, query(conn, f, p, step: "sent", submission: s.id))
      end
    else
      {:error, e} -> form_again(conn, f, p, e)
    end
  end

  defp query(conn, f, p, params),
    do: conn.request_path <> "?" <> URI.encode_query([lang: locale(conn, f, p)] ++ params)

  defp locale(conn, f, p),
    do: Definition.locale(f, texts(p["locale"]) ++ wanted(fetch_query_params(conn)))

  # the form with what was typed and what is wrong; only a stale token is replaced, a new one would look like a robot's
  defp form_again(conn, f, p, e) do
    locale = locale(conn, f, p)
    errors = page_errors(e)
    values = Map.take(p, ~w(type jurisdiction identity answers))
    v = %{errors: errors, values: values, files?: match?({:ok, [_ | _]}, uploads(p["files"]))}
    token = e.details[:form_token] || p["form_token"]
    v = if is_binary(token) and token != "", do: Map.put(v, :token, token), else: v

    case e.code do
      :unauthenticated -> Html.send(conn, 401, f, locale, {:message, "sign_in"})
      :gone -> Html.send(conn, 410, f, locale, {:message, "closed_md"})
      _ -> Html.send(conn, e.status, f, locale, form_view(conn, f, v))
    end
  end

  defp page_errors(%{details: %{fields: fields}}), do: fields
  defp page_errors(%{details: %{reason: "form_token"}}), do: %{"form" => "form_token"}
  defp page_errors(%{details: %{reason: "captcha" <> _}}), do: %{"captcha" => "captcha"}
  defp page_errors(%{code: :rate_limited}), do: %{"form" => "rate_limited"}
  defp page_errors(%{code: :payload_too_large}), do: %{"form" => "file_size"}
  defp page_errors(_), do: %{"form" => "unavailable"}

  defp status_page(conn, code, s, token, v) do
    conn = fetch_query_params(conn)
    p = Submissions.public(s)

    notice =
      cond do
        conn.query_params["new"] && p.state in ~w(received in_review processing) -> "success_md"
        conn.query_params["replied"] && p.state != "needs_info" -> "status_replied"
        true -> nil
      end

    v = Map.merge(%{token: token, notice: notice}, v)
    Html.send(conn, code, Forms.of(s), s.locale, {:status, p, v})
  end

  defp reply(conn, s, token) do
    with {:ok, conn} <- parse(conn, size(Forms.of(s))),
         {:ok, files} <- uploads(conn.body_params["files"]) do
      result = Submissions.reply(s, conn.body_params["text"], files)

      case {html?(conn), result} do
        {true, {:ok, s}} -> see(conn, status_path(s) <> "?replied=1")
        # nothing is asked any more: the status says so
        {true, {:error, %{code: :conflict}}} -> see(conn, status_path(s))
        {true, {:error, e}} -> reply_again(conn, s, token, e)
        {_, {:ok, s}} -> json(conn, 200, Submissions.public(s))
        {_, {:error, e}} -> Problem.send(conn, e)
      end
    else
      {:error, e} ->
        if html?(conn), do: reply_again(conn, s, token, e), else: Problem.send(conn, e)
    end
  end

  defp reply_again(conn, s, token, e) do
    text = if match?(%{"text" => _}, conn.body_params), do: conn.body_params["text"]

    errors =
      case page_errors(e) do
        %{"form" => code} ->
          %{"files" => code}

        # an uploaded file is wrong under the name of its field
        fields ->
          Map.new(fields, fn {k, code} -> {if(k == "text", do: k, else: "files"), code} end)
      end

    status_page(conn, e.status, s, token, %{errors: errors, text: text})
  end

  defp downloaded(conn, token, result) do
    case {Submissions.by_download(token), result} do
      {{:ok, s}, {:ok, link}} ->
        Html.send(conn, 200, Forms.of(s), s.locale, {:download, %{url: link.url}})

      {{:ok, s}, {:error, %{details: %{fields: fields}} = e}} ->
        Html.send(conn, e.status, Forms.of(s), s.locale, {:download, %{errors: fields}})

      {{:ok, s}, {:error, e}} ->
        Html.send(conn, e.status, Forms.of(s), s.locale, {:message, "error.not_ready"})

      _ ->
        dead_link(conn)
    end
  end

  # -- forms

  defp with_form(conn, org, project, slug, fun, refuse \\ &Problem.send/2) do
    with {:ok, row} <- Forms.by_path(org, project, slug),
         f = Definition.published(row),
         {:ok, conn} <- cors(conn, f) do
      if conn.method == "OPTIONS", do: preflight(conn), else: fun.(conn, f)
    else
      :error -> refuse.(conn, Error.new(:not_found, "no published form at this address"))
      {:error, e} -> refuse.(conn, e)
    end
  end

  defp definition(conn, f) do
    conn = fetch_query_params(conn)
    locale = Definition.locale(f, wanted(conn))

    if f.status == "closed" do
      closed(conn, f, locale)
    else
      body = f |> Definition.public(locale) |> with_html(conn, f, locale) |> Jason.encode!()

      etag =
        ~s("#{:crypto.hash(:sha256, body) |> Base.encode16(case: :lower) |> binary_part(0, 32)}")

      conn =
        conn
        |> put_resp_header("etag", etag)
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("ket-form-token", Submissions.form_token(f))
        |> put_resp_header("ket-form-jurisdiction", Submissions.suggest(f, ClientIP.region(conn)))
        |> put_resp_header("content-language", locale)

      if etag in get_req_header(conn, "if-none-match"),
        do: send_resp(conn, 304, ""),
        else: conn |> put_resp_content_type("application/json") |> send_resp(200, body)
    end
  end

  # the form as the hosted page has it, for the widget's shadow root; `user=1`: a user token says who asks
  defp with_html(body, %{query_params: %{"html" => "1"} = q}, f, locale) do
    view = {:form, %{widget: true, user?: q["user"] == "1", captcha: body.captcha}}

    Map.put(body, :html, %{
      form: f |> Page.body(locale, view) |> IO.iodata_to_binary(),
      css: Page.css(f, ":host"),
      success: Markdown.html(body.strings["success_md"]),
      dir: Page.dir(locale)
    })
  end

  defp with_html(body, _conn, _f, _locale), do: body

  defp closed(conn, f, locale) do
    text = Definition.strings(f, locale)["closed_md"]
    details = %{reason: "closed", locale: locale, html: Markdown.html(text)}
    Problem.send(conn, Error.new(:gone, text, details))
  end

  # who submitted before it closed can still confirm
  defp act(conn, %{status: "closed"} = f, "submit"),
    do: closed(conn, f, Definition.locale(f, wanted(fetch_query_params(conn))))

  defp act(conn, f, "submit") do
    with {:ok, conn} <- parse(conn, size(f)),
         p = conn.body_params,
         {:ok, files} <- uploads(p["files"]),
         {:ok, s, next} <- Submissions.submit(f, input(conn, p, files), client(conn, p)) do
      strings = Definition.strings(f, s.locale)

      json(conn, 202, %{
        status: if(next, do: "check_email", else: "received"),
        submission: s.id,
        verify: next,
        # the address behind an open email check is not proven: whoever typed it gets no link to its state
        status_url: if(next == nil, do: Submissions.status_url(s)),
        message: strings[if(next, do: "check_email", else: "success_md")]
      })
    else
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp act(conn, f, "verify") do
    with {:ok, conn} <- parse(conn, @json_overhead),
         %{"submission" => id, "code" => code} <- conn.body_params,
         true <- Submissions.of_form?(id, f) do
      verified(conn, Submissions.verify_code(id, code))
    else
      {:error, e} -> Problem.send(conn, e)
      _ -> verified(conn, Submissions.verify_code("", ""))
    end
  end

  defp act(conn, f, "resend") do
    case parse(conn, @json_overhead) do
      {:ok, conn} ->
        id = conn.body_params["submission"]
        if Submissions.of_form?(id, f), do: Submissions.resend(id)
        json(conn, 202, %{status: "check_email"})

      {:error, e} ->
        Problem.send(conn, e)
    end
  end

  defp verified(conn, {:ok, s}),
    do:
      json(conn, 200, %{
        status: Submissions.public_state(s),
        status_url: Submissions.status_url(s)
      })

  defp verified(conn, {:error, e}), do: Problem.send(conn, e)

  defp input(conn, p, files) do
    %{
      type: p["type"],
      jurisdiction: p["jurisdiction"],
      identity: map(p["identity"]),
      answers: map(p["answers"]),
      files: files,
      locale: texts(p["locale"]) ++ wanted(fetch_query_params(conn)),
      user_token: text(p["user_token"]),
      captcha_token: text(p["captcha_token"] || p["cap-token"]),
      form_token: p["form_token"],
      honeypot: p["website"]
    }
  end

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  # anything but a string reads as an invalid token, never as none
  defp text(v) when is_binary(v) or is_nil(v), do: v
  defp text(_), do: "invalid"

  defp client(conn, p) do
    geo = ClientIP.geo(conn)
    region = ClientIP.region(conn)

    %{
      source: if(p["source"] == "widget", do: "widget", else: "page"),
      ip: ClientIP.ip(conn),
      user_agent: user_agent(conn),
      region: region,
      country: (geo && geo[:country]) || (region && region |> String.split("-") |> hd())
    }
  end

  defp user_agent(conn), do: conn |> get_req_header("user-agent") |> List.first()

  # `?lang=` first, then Accept-Language in its order (weights are rare enough to ignore)
  defp wanted(conn) do
    accept =
      conn
      |> get_req_header("accept-language")
      |> Enum.flat_map(&String.split(&1, ","))
      |> Enum.map(&(&1 |> String.split(";") |> hd() |> String.trim()))
      |> Enum.reject(&(&1 in ["", "*"]))
      |> Enum.take(10)

    texts(conn.query_params["lang"]) ++ accept
  end

  defp texts(v), do: v |> List.wrap() |> Enum.filter(&is_binary/1)
  defp to_text(v), do: if(is_binary(v), do: v, else: "")

  # -- bodies

  defp size(f) do
    p = f.protection

    if Enum.any?(f.fields, &(&1["kind"] == "file")),
      do: p["max_files"] * p["max_file_bytes"] + @multipart_overhead,
      else: p["max_answer_bytes"] + @json_overhead
  end

  defp parse(conn, length) do
    opts =
      Plug.Parsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: [],
        json_decoder: Jason,
        length: length
      )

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
      {:error,
       Error.new(:invalid_input, "the body must be JSON, a urlencoded or a multipart form")}
  end

  # `files[<key>]`, one upload or a list of them; `""` is an empty file input
  defp uploads(none) when none in [nil, ""], do: {:ok, []}

  defp uploads(files) when is_list(files) or is_struct(files, Plug.Upload),
    do: {:error, Error.new(:invalid_input, "files: name each upload files[<field key>]")}

  # the path is Plug's own temporary file, never a client's name
  # sobelow_skip ["Traversal.FileModule"]
  defp uploads(%{} = files) do
    all = for {field, l} <- files, u <- List.wrap(l), do: {field, u}

    Enum.reduce_while(all, {:ok, []}, fn
      # an empty file input of an HTML form
      {_field, ""}, acc ->
        {:cont, acc}

      {field, %Plug.Upload{path: path}}, {:ok, acc} ->
        {:cont, {:ok, acc ++ [%{field: field, data: File.read!(path)}]}}

      {field, _}, _acc ->
        {:halt,
         {:error,
          Error.new(:invalid_input, "#{field}: send files as multipart/form-data uploads")}}
    end)
  end

  defp uploads(_),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "files: send files as multipart/form-data uploads named files[<field key>]"
       )}

  # -- answers

  defp answer(conn, {:ok, body}), do: json(conn, 200, body)
  defp answer(conn, {:error, e}), do: Problem.send(conn, e)

  # JSON of our own fields
  # sobelow_skip ["XSS.SendResp"]
  defp json(conn, status, body),
    do:
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))

  # -- CORS

  defp cors(conn, f) do
    case get_req_header(conn, "origin") do
      [] ->
        {:ok, conn}

      [origin | _] ->
        cond do
          origin in f.protection["allowed_origins"] ->
            {:ok,
             conn
             |> put_resp_header("access-control-allow-origin", origin)
             |> put_resp_header(
               "access-control-expose-headers",
               "etag, ket-form-token, ket-form-jurisdiction, retry-after"
             )
             |> put_resp_header("vary", "origin, accept-language")}

          own?(conn, origin) ->
            {:ok, conn}

          true ->
            {:error,
             Error.new(:forbidden, "this origin is not in the form's allowed_origins", %{
               reason: "origin"
             })}
        end
    end
  end

  defp own?(conn, origin) do
    host = URI.parse(origin).host
    is_binary(host) and host in [conn.host, URI.parse(Submissions.base()).host]
  end

  defp preflight(conn),
    do:
      conn
      |> put_resp_header("access-control-allow-methods", "GET, POST")
      |> put_resp_header("access-control-allow-headers", "content-type, if-none-match")
      |> put_resp_header("access-control-max-age", "600")
      |> send_resp(204, "")
end
