defmodule KetWeb.DataRequests do
  @moduledoc """
  The public JSON endpoints of data request forms (14 §16.2, §18, #274), under `/p/v1/dsr`, no key and no session:

    * `GET <org>/<project>/<slug>.json`: the published form in the wanted language (`?lang=`, `Accept-Language`), with
      an ETag. The headers `ket-form-token` (sent back as `form_token`) and `ket-form-jurisdiction` (preselect it)
      change per request. 404 for an unknown form, 410 with the closing text for a closed one.
    * `POST <org>/<project>/<slug>/submit`: JSON, urlencoded or multipart (uploads as `files[<field key>]`). Answers
      202 `{status, submission, verify, status_url, message}`, the same whoever the person is.
    * `POST …/<slug>/verify` `{submission, code}` and `POST …/<slug>/resend` `{submission}`: the emailed code.
    * `POST verify/<token>`: the emailed link's token. A GET answers 405: mail scanners open links.
    * `GET status/<token>.json`, `POST status/<token>/reply` `{text}` (or multipart with `files[<key>]`).
    * `POST download/<token>` `{code}`: `{url, expires_at}` of the export.

  The form paths answer CORS for the form's `protection.allowed_origins` and refuse any other foreign origin. The
  hosted pages (`GET <org>/<project>/<slug>`, `verify/<token>`, `status/<token>`, `download/<token>`) and the widget are
  #275's: they belong in `page/2`, over the same `Ket.DataRequests.Submissions` calls.
  """
  import Plug.Conn

  alias Ket.DataRequests.{Definition, Forms, Submissions}
  alias Ket.Error
  alias KetWeb.Plugs.ClientIP
  alias KetWeb.Problem

  @json_overhead 65_536
  @multipart_overhead 1_048_576
  @actions ~w(submit verify resend)

  @spec call(Plug.Conn.t(), [String.t()]) :: Plug.Conn.t()
  def call(conn, path) do
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    case Submissions.burst(ClientIP.ip(conn)) do
      :ok -> route(conn, conn.method, path)
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp route(conn, "POST", ["verify", token]), do: verified(conn, Submissions.verify(token))

  defp route(conn, "POST", ["download", token]) do
    with {:ok, conn} <- parse(conn, @json_overhead) do
      client = %{ip: ClientIP.ip(conn), user_agent: user_agent(conn)}
      answer(conn, Submissions.download(token, conn.body_params["code"], client))
    end
  end

  defp route(conn, "POST", ["status", token, "reply"]) do
    with {:ok, s} <- Submissions.by_status(token),
         f = Forms.of(s),
         {:ok, conn} <- parse(conn, size(f)),
         {:ok, files} <- uploads(conn.body_params["files"]),
         {:ok, s} <- Submissions.reply(s, conn.body_params["text"], files) do
      json(conn, 200, Submissions.public(s))
    else
      {:error, e} -> Problem.send(conn, e)
      %Plug.Conn{} = sent -> sent
    end
  end

  defp route(conn, m, [kind, name]) when kind == "status" and m in ["GET", "HEAD"] do
    with true <- String.ends_with?(name, ".json"),
         {:ok, s} <- Submissions.by_status(String.replace_suffix(name, ".json", "")) do
      json(conn, 200, Submissions.public(s))
    else
      _ -> page(conn, [kind, name])
    end
  end

  defp route(conn, m, [org, project, last]) when m in ["GET", "HEAD", "OPTIONS"] do
    if String.ends_with?(last, ".json"),
      do: with_form(conn, org, project, String.replace_suffix(last, ".json", ""), &definition/2),
      else: page(conn, [org, project, last])
  end

  defp route(conn, m, [org, project, slug, action])
       when m in ["POST", "OPTIONS"] and action in @actions,
       do: with_form(conn, org, project, slug, &act(&1, &2, action))

  defp route(conn, "GET", path), do: page(conn, path)

  defp route(conn, _m, _path),
    do:
      Problem.send(
        conn,
        Error.new(:method_not_allowed, "this path takes no #{conn.method} request")
      )

  # the hosted pages land here (#275)
  defp page(conn, ["verify", _token]),
    do:
      conn
      |> put_resp_header("allow", "POST")
      |> Problem.send(Error.new(:method_not_allowed, "confirm with a POST to this address"))

  defp page(conn, _path), do: Problem.send(conn, Error.new(:not_found, "not found"))

  # -- forms

  defp with_form(conn, org, project, slug, fun) do
    with {:ok, row} <- Forms.by_path(org, project, slug),
         f = Definition.published(row),
         {:ok, conn} <- cors(conn, f) do
      if conn.method == "OPTIONS", do: preflight(conn), else: fun.(conn, f)
    else
      :error -> Problem.send(conn, Error.new(:not_found, "no published form at this address"))
      {:error, e} -> Problem.send(conn, e)
    end
  end

  defp definition(conn, f) do
    conn = fetch_query_params(conn)
    locale = Definition.locale(f, wanted(conn))

    if f.status == "closed" do
      closed(conn, f, locale)
    else
      body = f |> Definition.public(locale) |> Jason.encode!()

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

  defp closed(conn, f, locale) do
    text = Definition.strings(f, locale)["closed_md"]
    Problem.send(conn, Error.new(:gone, text, %{reason: "closed", locale: locale}))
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
      %Plug.Conn{} = sent -> sent
    end
  end

  defp act(conn, f, "verify") do
    with {:ok, conn} <- parse(conn, @json_overhead),
         %{"submission" => id, "code" => code} <- conn.body_params,
         true <- Submissions.of_form?(id, f) do
      verified(conn, Submissions.verify_code(id, code))
    else
      %Plug.Conn{} = sent -> sent
      _ -> verified(conn, Submissions.verify_code("", ""))
    end
  end

  defp act(conn, f, "resend") do
    with {:ok, conn} <- parse(conn, @json_overhead) do
      id = conn.body_params["submission"]
      if Submissions.of_form?(id, f), do: Submissions.resend(id)
      json(conn, 202, %{status: "check_email"})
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
      locale:
        Enum.filter(List.wrap(p["locale"]), &is_binary/1) ++ wanted(fetch_query_params(conn)),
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

    Enum.filter(List.wrap(conn.query_params["lang"]), &is_binary/1) ++ accept
  end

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
      Problem.send(conn, Error.new(:payload_too_large, "the request body is too large"))

    _ in [
      Plug.Parsers.UnsupportedMediaTypeError,
      Plug.Parsers.ParseError,
      Plug.Parsers.BadEncodingError,
      Plug.Conn.InvalidQueryError
    ] ->
      Problem.send(
        conn,
        Error.new(:invalid_input, "the body must be JSON, a urlencoded or a multipart form")
      )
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
