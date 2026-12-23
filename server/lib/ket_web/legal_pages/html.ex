defmodule KetWeb.LegalPages.Html do
  @moduledoc """
  The HTML of the signing and verification pages (22 §14): one document with the project's three theme inputs
  (`Ket.DataRequests.Theme`), the shared form styles, and a policy that allows only this page's own style and script
  (a nonce), the release's fonts and the document's PDF in a frame. Links carry a secret: nothing is cached, indexed or
  sent on as a referrer. Every value is escaped here (`h/1`); texts are plain, from `Ket.Legal.SignText`.
  """
  import Plug.Conn

  alias Ket.DataRequests.Theme
  alias Ket.Legal.{Documents, Envelopes, Markdown, Signature, Signing, SignText, SignTokens}

  @dir Path.expand("../../../priv/static/sign", __DIR__)
  @files %{
    "sign.js" => "text/javascript",
    "hand-flow.woff2" => "font/woff2",
    "hand-note.woff2" => "font/woff2",
    "hand-ink.woff2" => "font/woff2"
  }
  @css_path Path.join(@dir, "page.css")
  @external_resource @css_path
  @css File.read!(@css_path)
  @assets for {name, type} <- @files,
              body = File.read!(Path.join(@dir, name)),
              into: %{},
              do:
                {name,
                 %{
                   type: type,
                   body: body,
                   hash:
                     :sha256
                     |> :crypto.hash(body)
                     |> Base.encode16(case: :lower)
                     |> binary_part(0, 16)
                 }}

  for {name, _} <- @files, do: @external_resource(Path.join(@dir, name))

  @doc "A file of the release by name, or nil."
  def asset(name), do: @assets[name]

  # sobelow_skip ["XSS.SendResp", "XSS.ContentType"]
  def send_asset(conn, file) do
    conn = fetch_query_params(conn)
    etag = ~s("#{file.hash}")

    cache =
      if conn.query_params["v"] == file.hash,
        do: "public, max-age=31536000, immutable",
        else: "public, max-age=3600"

    conn =
      conn
      |> put_resp_header("cache-control", cache)
      |> put_resp_header("etag", etag)
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_content_type(file.type)

    cond do
      etag in get_req_header(conn, "if-none-match") -> send_resp(conn, 304, "")
      conn.method == "HEAD" -> send_resp(conn, 200, "")
      true -> send_resp(conn, 200, file.body)
    end
  end

  # --- pages --------------------------------------------------------------------------------------------------------

  @doc "The page of a signer in `state` (`Ket.Legal.Signing.gate/2`); `extra`: `errors` (text keys), `values`."
  def sign(conn, status, v, state, extra) do
    c = %{
      v: v,
      l: v.envelope.locale,
      errors: extra[:errors] || %{},
      values: extra[:values] || %{},
      vars: %{
        "title" => v.document.title,
        "company" => v.company,
        "email" => masked(v.signer.data["email"]),
        "minutes" => v.options["code_ttl_min"]
      }
    }

    {title, body} = view(state, c)
    wide = if state == :sign, do: " wide"
    page(conn, status, c.l, theme(v.options), title, body, wide)
  end

  @doc "A page without a document: a dead link, too many requests."
  def message(conn, status, locale, "link"),
    do:
      note_page(
        conn,
        status,
        locale,
        SignText.t(locale, "link_title"),
        SignText.t(locale, "link_lead")
      )

  def message(conn, status, locale, key),
    do: note_page(conn, status, locale, SignText.t(locale, key), nil)

  defp note_page(conn, status, locale, title, text),
    do: page(conn, status, locale, %{}, title, [h1(title), if(text, do: lead(text), else: [])])

  @doc "The verification page; `r` has `hash` and `found` (nil: not ours) after a check, or `error` with its `vars`."
  def verify(conn, status, locale, r) do
    t = &SignText.t(locale, &1)
    error = r[:error] && SignText.t(locale, r.error, r[:vars] || %{})

    result =
      cond do
        not Map.has_key?(r, :found) ->
          []

        r.found ->
          found(r.found, locale)

        true ->
          result("no", t.("verify_no"), [~s(<p class="md">), h(t.("verify_no_lead")), "</p>"])
      end

    body = [
      h1(t.("verify_title")),
      ~s(<div aria-live="polite">),
      result,
      "</div>",
      ~s(<form method="post" action="/p/v1/legal/verify" enctype="multipart/form-data" data-verify>),
      ~s(<div class="field"><label for="file">),
      h(t.("verify_file")),
      ~s(</label><input id="file" type="file" name="file" accept="application/pdf,.pdf"></div>),
      ~s(<div class="field"><label for="hash">),
      h(t.("verify_hash")),
      ~s(</label><input id="hash" name="hash" class="mono" autocomplete="off" spellcheck="false" maxlength="200" value="),
      h(r[:hash] || ""),
      ~s("),
      invalid(error, "hash"),
      ">",
      err(error, "hash"),
      "</div>",
      actions([button(t.("verify_check"))]),
      "</form>"
    ]

    page(conn, status, locale, %{}, t.("verify_title"), body)
  end

  defp found(f, locale) do
    t = &SignText.t(locale, &1)

    result(
      "ok",
      t.("verify_ok"),
      facts([
        {t.("document"), "#{f.title} (#{f.number}, v#{f.version})"},
        {SignText.t(locale, "verify_ok_#{f.kind}", %{"date" => SignText.at(f.date)}), nil}
      ])
    )
  end

  defp result(kind, title, body),
    do: [
      ~s(<section class="result ),
      kind,
      ~s(">),
      mark(kind),
      "<div><h2>",
      h(title),
      "</h2>",
      body,
      "</div></section>"
    ]

  defp mark("ok"),
    do:
      ~s(<svg viewBox="0 0 24 24" aria-hidden="true"><path pathLength="1" d="M5 12.5l4.5 4.5L19 7.5"/></svg>)

  defp mark(_),
    do:
      ~s(<svg viewBox="0 0 24 24" aria-hidden="true"><path pathLength="1" d="M7 7l10 10M17 7L7 17"/></svg>)

  # --- the states of a signer --------------------------------------------------------------------------------------

  defp view(:access, c) do
    check(c, "access", [
      input(c, "code", "access", ~s(autocomplete="off" maxlength="64" required autofocus))
    ])
  end

  defp view(:code, c) do
    s = c.v.signer
    ttl = c.v.options["code_ttl_min"] * 60

    if s.code_sent_at && DateTime.diff(DateTime.utc_now(), s.code_sent_at) < ttl do
      {title, form} =
        check(c, "code", [
          input(
            c,
            "code",
            "code",
            ~s(class="code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9 ]*" maxlength="7" required autofocus)
          )
        ])

      {title, [form, step("send_code", ["again"], button(t(c, "resend"), "ghost"))]}
    else
      title = t(c, "code_title")
      # a mail scanner opens links too: only a person asks for the code
      {title,
       [
         h1(title),
         lead(t(c, "code_lead")),
         step("send_code", [], [
           err(error(c, "code"), "code"),
           actions([button(t(c, "send_code"))])
         ])
       ]}
    end
  end

  defp view(:waiting, c), do: say(c, "waiting_title", "waiting_lead")
  defp view(:signed, c), do: done(c, "done_title", lead(t(c, "done_lead")))
  defp view(:declined, c), do: say(c, "declined_title", nil)
  defp view({:closed, status}, c), do: say(c, "closed_title", "closed_#{status}")

  defp view(:complete, c) do
    done(c, "complete_title", [
      facts([
        {t(c, "document"), c.v.document.number},
        {t(c, "hash"), {:mono, c.v.envelope.final_sha256}}
      ]),
      ~s(<p class="actions mt"><a class="btn" href="),
      h(path(c, "/signed.pdf")),
      ~s(">),
      h(t(c, "download")),
      "</a></p>"
    ])
  end

  defp view(:sign, c) do
    title = t(c, "sign_title")

    {title,
     [
       ~s(<section class="doc"><header>),
       h1(title),
       lead(t(c, "from")),
       ~s(<div class="meta"><a href="),
       h(path(c, "/document.pdf")),
       ~s(" target="_blank" rel="noopener">),
       h(t(c, "open_pdf")),
       ~s(</a><span class="mono" title="),
       h(c.v.version.sha256),
       ~s(">),
       h(t(c, "hash")),
       " ",
       h(String.slice(c.v.version.sha256, 0, 16)),
       "…</span></div></header>",
       document(c),
       ~s(<div class="jump"><a class="btn" href="#sign">),
       h(t(c, "signature")),
       "</a></div></section>",
       ~s(<aside id="sign">),
       sign_form(c),
       decline_form(c),
       "</aside>"
     ]}
  end

  defp say(c, title, text),
    do: {t(c, title), [h1(t(c, title)), if(text, do: lead(t(c, text)), else: [])]}

  defp done(c, title, body),
    do: {t(c, title), [~s(<div class="seal">), mark("ok"), "</div>", h1(t(c, title)), body]}

  defp check(c, name, fields) do
    title = t(c, "#{name}_title")
    text = if name == "code", do: "code_sent", else: "access_lead"

    {title,
     [h1(title), lead(t(c, text)), step(name, [], [fields, actions([button(t(c, "continue"))])])]}
  end

  # an uploaded PDF is shown as it is, a rendered document as text whose boxes fill while one signs
  defp document(%{v: %{version: %{source: "uploaded"}}} = c) do
    [
      ~s(<iframe class="pdf" src="),
      h(path(c, "/document.pdf")),
      ~s(#view=FitH" title="),
      h(c.v.document.title),
      ~s("></iframe>)
    ]
  end

  defp document(c) do
    html = c.v.version |> Documents.markdown(false) |> Markdown.blocks() |> Markdown.html()
    names = signed(c)

    # the boxes of the text come in the order of the envelope's fields: both follow the signature tags
    {parts, _} =
      ~r/<span class="ket-field" data-kind="(\w+)" data-role="\w+">([^<]*)<\/span>/
      |> Regex.split(html, include_captures: true)
      |> Enum.map_reduce(c.v.envelope.fields, fn part, fields ->
        case {Regex.run(
                ~r/\A<span class="ket-field" data-kind="(\w+)" data-role="\w+">([^<]*)</,
                part
              ), fields} do
          {[_, kind, label], [f | rest]} -> {box(kind, label, f, c, names), rest}
          _ -> {part, fields}
        end
      end)

    [~s(<article class="paper md">), parts, "</article>"]
  end

  # `label` is escaped HTML of the document
  defp box(kind, label, f, c, names) do
    cond do
      f["signer"] == c.v.signer.id ->
        [
          ~s(<span class="box mine" data-fill="),
          kind,
          ~s("><i></i><small>),
          label,
          "</small></span>"
        ]

      who = names[f["signer"]] ->
        text = if kind == "date_signed", do: who.at, else: who.name
        [~s(<span class="box"><i>), h(text), "</i><small>", label, "</small></span>"]

      true ->
        [~s(<span class="box"><i></i><small>), label, "</small></span>"]
    end
  end

  # who has signed already, for the boxes of the others
  defp signed(c) do
    case Envelopes.signers_of(c.v.envelope) do
      {:ok, signers} ->
        for s <- signers,
            s.status == "signed",
            into: %{},
            do:
              {s.id,
               %{
                 name: s.data["signature"]["name"],
                 at: Date.to_iso8601(DateTime.to_date(s.signed_at))
               }}

      _ ->
        %{}
    end
  end

  defp sign_form(c) do
    v = c.v
    name = given(c, "name") || v.signer.data["name"]

    [
      ~s(<form method="post" action="),
      h(path(c, "")),
      ~s(" data-sign data-draw-error="),
      h(SignText.t(c.l, "err_draw")),
      ~s("><input type="hidden" name="step" value="sign"><input type="hidden" name="sha256" value="),
      h(v.version.sha256),
      ~s("><h2>),
      h(t(c, "signature")),
      "</h2>",
      if(e = error(c, "form"), do: [~s(<p class="err" role="alert">), h(e), "</p>"], else: []),
      input(c, "name", "name", ~s(autocomplete="name" maxlength="100" required), name),
      switch(c),
      ~s(<div class="ways"><fieldset class="hands" data-typed><legend>),
      h(t(c, "style")),
      ~s(</legend><div class="choices">),
      hands(c, name),
      ~s(</div></fieldset><div class="field pad" data-drawn hidden><canvas tabindex="0" role="img" aria-label="),
      h(t(c, "draw_label")),
      ~s("></canvas><div class="tools"><button type="button" class="link" data-undo disabled>),
      h(t(c, "undo")),
      ~s(</button><button type="button" class="link" data-clear disabled>),
      h(t(c, "clear")),
      ~s(</button></div><input type="hidden" name="strokes" value="),
      h(given(c, "strokes") || ""),
      ~s("><p class="err" id="e-strokes" role="alert">),
      h(error(c, "strokes") || ""),
      "</p></div></div>",
      initials(c, name),
      for(f <- Signing.texts(v), do: text_field(c, f)),
      ~s(<details class="consent"><summary>),
      h(t(c, "consent_title")),
      ~s(</summary><div class="md">),
      v |> Signing.disclosure() |> Markdown.blocks() |> Markdown.html(),
      ~s(</div></details><div class="field"><label class="choice check"><input type="checkbox" name="consent" value="1" required),
      if(given(c, "consent"), do: " checked", else: ""),
      invalid(error(c, "consent"), "consent"),
      "><span>",
      h(t(c, "consent")),
      "</span></label>",
      err(error(c, "consent"), "consent"),
      "</div>",
      actions([button(t(c, "sign"))]),
      "</form>"
    ]
  end

  # drawing needs the script, which shows the switch
  defp switch(c) do
    kind = if given(c, "kind") == "drawn", do: "drawn", else: "typed"

    [
      ~s(<div class="switch" role="radiogroup" hidden>),
      for({value, label} <- [{"typed", "type"}, {"drawn", "draw"}]) do
        [
          ~s(<label><input type="radio" name="kind" value="),
          value,
          ~s("),
          if(value == kind, do: " checked", else: ""),
          "><span>",
          h(t(c, label)),
          "</span></label>"
        ]
      end,
      "</div>"
    ]
  end

  defp hands(c, name) do
    hand = given(c, "hand") || hd(Signature.hands())

    for {id, n} <- Enum.with_index(Signature.hands(), 1) do
      [
        ~s(<label class="choice"><input type="radio" name="hand" value="),
        id,
        ~s("),
        if(id == hand, do: " checked", else: ""),
        ~s( aria-label="),
        h("#{t(c, "style")} #{n}"),
        ~s("><span class="hand ),
        id,
        ~s(" data-name>),
        h(name),
        "</span></label>"
      ]
    end
  end

  defp initials(c, name) do
    if Signing.initials?(c.v) do
      value = given(c, "initials") || Signature.initials(name)
      attrs = ~s(autocomplete="off" maxlength="6" required)
      input(c, "initials", "initials", attrs, value)
    else
      []
    end
  end

  defp text_field(c, f) do
    key = f["key"]
    values = if is_map(c.values["fields"]), do: c.values["fields"], else: %{}
    error = c.errors[key] && SignText.t(c.l, c.errors[key], %{"label" => f["label"]})
    value = if is_binary(values[key]), do: values[key], else: ""

    [
      ~s(<div class="field"><label for="),
      key,
      ~s(">),
      h(f["label"]),
      if(f["required"], do: [], else: [~s( <span class="opt">), h(t(c, "optional")), "</span>"]),
      ~s(</label><input id="),
      key,
      ~s(" name="fields[),
      key,
      ~s(]" maxlength="300" value="),
      h(value),
      ~s("),
      if(f["required"], do: " required", else: ""),
      invalid(error, key),
      ">",
      err(error, key),
      "</div>"
    ]
  end

  defp decline_form(c) do
    [
      ~s(<details class="decline"><summary>),
      h(t(c, "decline_title")),
      "</summary>",
      step("decline", [], [
        ~s(<div class="field"><label for="reason">),
        h(t(c, "reason")),
        ~s( <span class="opt">),
        h(t(c, "optional")),
        ~s(</span></label><textarea id="reason" name="reason" maxlength="1000"></textarea></div>),
        actions([button(t(c, "decline"), "danger")])
      ]),
      "</details>"
    ]
  end

  # --- parts --------------------------------------------------------------------------------------------------------

  defp t(c, key), do: SignText.t(c.l, key, c.vars)
  defp error(c, key), do: c.errors[key] && SignText.t(c.l, c.errors[key], c.vars)
  # what was typed, never trusted to be a text
  defp given(c, key), do: if(is_binary(c.values[key]), do: c.values[key])

  defp path(c, rest),
    do: "/p/v1/sign/#{c.v.signer.id |> SignTokens.link() |> elem(0)}#{rest}"

  defp h(s), do: s |> to_string() |> Plug.HTML.html_escape()
  defp h1(s), do: ["<h1>", h(s), "</h1>"]
  defp lead(s), do: [~s(<p class="md">), h(s), "</p>"]
  defp actions(items), do: [~s(<div class="actions">), items, "</div>"]
  defp button(text, kind \\ ""), do: [~s(<button class="btn ), kind, ~s(">), h(text), "</button>"]

  defp step(name, classes, inner),
    do: [
      ~s(<form method="post" class="),
      Enum.join(classes, " "),
      ~s("><input type="hidden" name="step" value="),
      name,
      ~s(">),
      inner,
      "</form>"
    ]

  defp input(c, name, label, attrs, value \\ "") do
    error = error(c, name)

    [
      ~s(<div class="field"><label for="),
      name,
      ~s(">),
      h(t(c, label)),
      ~s(</label><input id="),
      name,
      ~s(" name="),
      name,
      ~s(" value="),
      h(value),
      ~s(" ),
      attrs,
      invalid(error, name),
      ">",
      err(error, name),
      "</div>"
    ]
  end

  defp invalid(nil, _id), do: ""
  defp invalid(_error, id), do: ~s( aria-invalid="true" aria-describedby="e-#{id}")
  defp err(nil, _id), do: []
  defp err(error, id), do: [~s(<p class="err" role="alert" id="e-), id, ~s(">), h(error), "</p>"]

  defp facts(pairs) do
    [
      ~s(<dl class="facts">),
      for {k, v} <- pairs do
        case v do
          nil -> [~s(<div class="one"><dd>), h(k), "</dd></div>"]
          {:mono, v} -> ["<div><dt>", h(k), ~s(</dt><dd class="mono">), h(v), "</dd></div>"]
          v -> ["<div><dt>", h(k), "</dt><dd>", h(v), "</dd></div>"]
        end
      end,
      "</dl>"
    ]
  end

  # the first letter and the domain: who holds only the link learns no address from the page
  defp masked(email) do
    [local, domain] = String.split(email, "@", parts: 2)
    String.first(local) <> "•••@" <> domain
  end

  defp theme(o), do: Map.take(o, ~w(accent background contrast scheme))

  # every value was escaped above
  # sobelow_skip ["XSS.SendResp"]
  defp page(conn, status, locale, theme, title, body, class \\ nil) do
    nonce = Base.encode64(:crypto.strong_rand_bytes(16))

    fonts =
      for name <- Signature.hands() do
        file = "hand-#{name}.woff2"

        "@font-face{font-family:ket-#{name};src:url(/p/v1/sign/#{file}?v=#{@assets[file].hash}) format(\"woff2\");font-display:block}"
      end

    html = [
      ~s(<!doctype html><html lang="),
      h(locale),
      ~s("><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>),
      h(title),
      ~s(</title><style nonce="),
      nonce,
      ~s(">),
      Theme.css(theme, ":root"),
      fonts,
      @css,
      ~s(</style></head><body><main class="dsr sg),
      class || "",
      ~s(">),
      body,
      ~s(</main><script nonce="),
      nonce,
      ~s(" src="/p/v1/sign/sign.js?v=),
      @assets["sign.js"].hash,
      ~s("></script></body></html>)
    ]

    csp =
      "default-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'; frame-src 'self'; " <>
        "font-src 'self'; img-src 'self' data:; style-src 'nonce-#{nonce}'; script-src 'nonce-#{nonce}'"

    conn
    |> put_resp_header("content-security-policy", csp)
    # not `no-referrer`: it would make the Origin of a post `null`
    |> put_resp_header("referrer-policy", "same-origin")
    |> put_resp_header("content-language", locale)
    |> put_resp_content_type("text/html")
    |> send_resp(status, if(conn.method == "HEAD", do: "", else: html))
  end
end
