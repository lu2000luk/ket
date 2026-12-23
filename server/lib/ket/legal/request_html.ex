defmodule Ket.Legal.RequestHtml do
  @moduledoc """
  The HTML of a request page and its status page (22 §16.2, §16.5). Every step is a page of its own that works without
  JavaScript; the only script is the owner's Cap widget. Pages of a request that was not proven show nothing that was
  typed. `v` holds `form` (the parts of `Ket.Legal.RequestForm`), `locale`, `company`, `nonce`, `base` (before the
  logo's path) and `langs` (`[{locale, href}]`).
  """
  alias Ket.DataRequests
  alias Ket.Legal.{Page, RequestCopy, RequestForm}

  @previews ~w(pick form sent code verify check needs_review signing signed rejected closed)

  @doc "The pages `sample/5` can show."
  def previews, do: @previews

  defp t(v, key, values \\ %{}),
    do:
      RequestCopy.text(
        v.form["content"],
        v.locale,
        key,
        Map.put_new(values, "company", v.company)
      )

  # --- asking ------------------------------------------------------------------------------------------------------

  @doc "The choice of a document; without a choice of its own the first one is taken."
  def pick(v, offers) do
    shell(v, "title", [
      h1(v, "title"),
      ~s(<form method="get">),
      lang(v),
      ~s(<fieldset><legend>),
      esc(t(v, "pick")),
      ~s(</legend><div class="choices">),
      for {o, i} <- Enum.with_index(offers) do
        [
          ~s(<label class="choice"><input type="radio" name="document" value="#{esc(o.key)}"#{if i == 0, do: " checked"}><span>),
          esc(RequestForm.label(o, v.form, v.locale)),
          if(h = RequestForm.text(o.doc["help"], v.form, v.locale),
            do: [~s(<span class="hint">), esc(h), "</span>"],
            else: ""
          ),
          "</span></label>"
        ]
      end,
      "</div></fieldset>",
      button(t(v, "pick_button")),
      "</form>",
      languages(v)
    ])
  end

  @doc """
  The questions of offer `o`. `x`: `token`, `values` and `errors` (`RequestForm.parse/4`), `captcha`
  (`Captcha.public/1`), `others` (the address of the choice, or nil), `email` (the proven address: the form changes a
  request).
  """
  def form(v, o, x) do
    x =
      Map.merge(%{values: %{}, errors: %{}, others: nil, email: nil, captcha: nil, token: nil}, x)

    inputs = RequestForm.inputs(v.form, o, v.locale)

    {title, save, languages, captcha} =
      if x.email,
        do: {"edit", "save", "", nil},
        else: {"title", "submit", languages(v), x.captcha}

    shell(
      v,
      title,
      [
        h1(v, title),
        ~s(<div class="md"><p>),
        esc(RequestForm.label(o, v.form, v.locale)),
        others(v, x.others),
        "</p></div>",
        ~s(<form method="post" novalidate>),
        hidden("form_token", x.token),
        hidden("document", o.key),
        lang(v),
        summary(v, inputs, x.errors),
        ~s(<div class="trap" aria-hidden="true"><label>Reply URL <input name="reply_url" tabindex="-1" autocomplete="off"></label></div>),
        for section <- [:company, :signatory, :details, :more],
            [_ | _] = l <- [Enum.filter(inputs, &(&1.section == section))] do
          [
            ~s(<section class="part"><h2>),
            esc(t(v, to_string(section))),
            ~s(</h2><div class="cells">),
            Enum.map(l, &field(v, &1, x.values, x.errors, x.email)),
            "</div></section>"
          ]
        end,
        captcha(v, captcha, x.errors),
        legal(t(v, "legal")),
        button(t(v, save)),
        "</form>",
        languages
      ],
      cap(captcha, v.nonce)
    )
  end

  defp others(_v, nil), do: ""

  defp others(v, href),
    do: [~s( · <a href="), esc(href), ~s(">), esc(t(v, "other")), "</a>"]

  defp legal(""), do: ""
  defp legal(md), do: [~s(<div class="md legal-note">), Page.article(md), "</div>"]

  # every error once at the top, linked to its field
  defp summary(_v, _inputs, errors) when errors == %{}, do: ""

  defp summary(v, inputs, errors) do
    [
      ~s(<div class="summary" role="alert" tabindex="-1" autofocus><h2>),
      esc(t(v, "err_summary")),
      "</h2><ul>",
      for i <- inputs, {key, values} <- List.wrap(errors[i.name]) do
        [
          ~s(<li><a href="##{id(i.name)}">),
          esc(name(v, i)),
          "</a>: ",
          esc(t(v, key, values)),
          "</li>"
        ]
      end,
      for {k, {key, values}} <- errors, k in ~w(form captcha) do
        ["<li>", esc(t(v, key, values)), "</li>"]
      end,
      "</ul></div>"
    ]
  end

  defp name(v, %{label: {:key, k}}), do: t(v, k)
  defp name(_v, %{label: l}), do: l

  defp id(name), do: "f-" <> String.replace(name, ".", "-")

  defp field(v, %{name: "email"}, _values, _errors, email) when is_binary(email) do
    [
      ~s(<div class="cell"><div class="field"><span class="legend">),
      esc(t(v, "email")),
      "</span><span>",
      esc(email),
      "</span></div></div>"
    ]
  end

  defp field(v, i, values, errors, _email) do
    error = with {key, x} <- errors[i.name], do: t(v, key, x)
    help = help(v, i)
    id = id(i.name)
    attrs = attrs(i, id, error, help)
    value = Map.get(values, i.name, preset(i))

    [
      ~s(<div class="cell#{wide(i)}"><div class="field">),
      labelled(v, i, id, value, attrs),
      if(help, do: ~s(<p class="hint" id="#{id}-h">#{esc(help)}</p>), else: ""),
      if(error, do: ~s(<p class="err" id="#{id}-e">#{esc(error)}</p>), else: ""),
      "</div></div>"
    ]
  end

  defp wide(%{kind: k}) when k in [:textarea, :lines, :checkbox], do: " wide"
  defp wide(%{name: n}) when n in ~w(legal_name email), do: " wide"
  defp wide(_), do: ""

  defp attrs(i, id, error, help) do
    about = [error && id <> "-e", help && id <> "-h"] |> Enum.filter(& &1) |> Enum.join(" ")

    [
      {true, ~s( id="#{id}" name="#{esc(i.name)}")},
      {i.required, " required"},
      {i.autocomplete, ~s( autocomplete="#{i.autocomplete}")},
      {error, ~s( aria-invalid="true")},
      {about != "", ~s( aria-describedby="#{about}")}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map_join(&elem(&1, 1))
  end

  defp labelled(v, %{kind: :checkbox} = i, _id, value, attrs) do
    checked = if value in ["1", "on", "true"], do: " checked"

    [
      ~s(<label class="choice check"><input type="checkbox" value="1"#{attrs}#{checked}><span>),
      esc(name(v, i)),
      "</span></label>"
    ]
  end

  defp labelled(v, i, id, value, attrs) do
    optional = if not i.required, do: ~s| <span class="opt">(#{esc(t(v, "optional"))})</span>|

    [
      ~s(<label for="#{id}">#{esc(name(v, i))}#{optional}</label>),
      control(v, i, value, attrs)
    ]
  end

  defp help(v, %{help: {:key, k}}), do: t(v, k)

  defp help(v, %{kind: :lines, help: h}),
    do: Enum.join(Enum.filter([h, t(v, "lines_help")], & &1), " ")

  defp help(_v, %{help: h}), do: h

  # what the document says when the customer changes nothing
  defp preset(%{preset: true}), do: "1"
  defp preset(%{preset: l}) when is_list(l), do: Enum.join(l, "\n")
  defp preset(%{preset: p}) when is_binary(p) or is_number(p), do: to_string(p)
  defp preset(_), do: ""

  defp control(v, %{kind: :country}, value, attrs) do
    options(t(v, "country_choose"), RequestForm.countries(), value, attrs)
  end

  defp control(v, %{kind: :select} = i, value, attrs),
    do: options(t(v, "choose"), i.options, value, attrs)

  defp control(_v, %{kind: k}, value, attrs) when k in [:textarea, :lines],
    do: [~s(<textarea rows="3"#{attrs}>), "\n", esc(value), "</textarea>"]

  defp control(_v, i, value, attrs) do
    {type, more} =
      case i.kind do
        :email -> {"email", ""}
        :website -> {"text", ~s( inputmode="url")}
        :number -> {"text", ~s( inputmode="decimal")}
        _ -> {"text", ""}
      end

    ~s(<input type="#{type}"#{more} maxlength="#{i.max}" value="#{esc(value)}"#{attrs}>)
  end

  defp options(first, list, value, attrs) do
    [
      "<select#{attrs}>",
      ~s(<option value="">),
      esc(first),
      "</option>",
      for {k, name} <- list do
        ~s(<option value="#{esc(k)}"#{if k == value, do: " selected"}>#{esc(name)}</option>)
      end,
      "</select>"
    ]
  end

  defp captcha(_v, nil, _errors), do: ""
  # a preview runs no script: the place of it
  defp captcha(_v, %{script: ""}, _errors), do: ~s(<div class="note">CAPTCHA</div>)

  defp captcha(v, c, errors) do
    error = with {key, x} <- errors["captcha"], do: t(v, key, x)

    [
      ~s(<div class="field" id="f-captcha"><cap-widget data-cap-api-endpoint="#{esc(c.endpoint)}"></cap-widget>),
      ~s(<noscript><p class="note">#{esc(t(v, "captcha_noscript"))}</p></noscript>),
      if(error, do: ~s(<p class="err">#{esc(error)}</p>), else: ""),
      "</div>"
    ]
  end

  defp cap(%{script: "http" <> _ = script}, nonce),
    do: [
      ~s(<script nonce="#{nonce}">window.CAP_SCRIPT_NONCE=window.CAP_CSS_NONCE="#{nonce}"</script>),
      ~s(<script nonce="#{nonce}" src="#{esc(script)}" defer></script>)
    ]

  defp cap(_c, _nonce), do: ""

  # --- the mailbox -------------------------------------------------------------------------------------------------

  @doc "After sending: where the link or code went is not repeated. `x`: `resent`, `error`."
  def sent(v, x \\ %{}) do
    ver = v.form["verification"]
    code? = ver["email"] == "code"

    valid = RequestForm.valid(ver[if(code?, do: "code_ttl_min", else: "link_ttl_min")])
    text = t(v, if(code?, do: "code_text", else: "sent_text"), %{"valid" => valid})
    error = if x[:error], do: t(v, "err_code")

    shell(v, "sent", [
      h1(v, "sent"),
      md(text),
      if(code?,
        do: [
          ~s(<form method="post" novalidate>),
          hidden("step", "code"),
          ~s(<div class="field"><label for="f-code">),
          esc(t(v, "code")),
          ~s(</label><input class="code" id="f-code" name="code" inputmode="numeric" autocomplete="one-time-code" maxlength="12" required autofocus),
          if(error, do: ~s( aria-invalid="true" aria-describedby="f-code-e"), else: ""),
          ">",
          if(error, do: [~s(<p class="err" id="f-code-e">), esc(error), "</p>"], else: ""),
          "</div>",
          button(t(v, "code_button")),
          "</form>"
        ],
        else: ""
      ),
      ~s(<form method="post">),
      hidden("step", "resend"),
      if(x[:resent], do: note(t(v, "resent")), else: ""),
      button(t(v, "resend"), "ghost"),
      "</form>"
    ])
  end

  @doc "The page behind the mailed link; only its button counts."
  def verify(v, o) do
    document = RequestForm.label(o, v.form, v.locale)

    shell(v, "verify", [
      h1(v, "verify"),
      md(t(v, "verify_text", %{"document" => document})),
      ~s(<form method="post">),
      button(t(v, "verify_button")),
      "</form>"
    ])
  end

  # --- the status --------------------------------------------------------------------------------------------------

  @doc """
  How the request `r` stands. `x`: `path` (its address), `preview` (`RequestForm.filled/5` or nil), `sign`
  (`RequestFlow.sign_url/1`), `service` (`RequestFlow.service/1`), `number` (of the document),
  `again` (the page to start at, or nil).
  """
  def status(v, r, o, x) do
    # the envelope waits for the owner once the customer has signed
    state =
      case {r.status, x[:sign]} do
        {"verified", _} -> "check"
        {"signing", :signed} -> "waiting"
        {"rejected", _} when r.reason == "declined" -> "declined"
        {s, _} when s in ~w(needs_review approved signing signed rejected expired) -> s
        _ -> "expired"
      end

    values = %{"email" => r.body["email"], "service" => x[:service]}

    shell(v, state, [
      h1(v, state, values),
      md(t(v, text_key(state, x), values)),
      if(r.status == "rejected" and r.body["answer"],
        do: [~s(<div class="note">), Page.article(r.body["answer"]), "</div>"],
        else: ""
      ),
      action(state, v, o, x),
      facts(v, r, o, x),
      if(state == "check", do: sheet(v, x), else: "")
    ])
  end

  defp text_key("signing", %{service: name}) when is_binary(name), do: "signing_service_text"
  defp text_key(state, _x), do: state <> "_text"

  # out of a frame: the signature page is never framed
  defp action("check", v, o, x) do
    key = if o && o.doc["approval"] == "auto", do: "confirm_auto", else: "confirm_review"

    [
      ~s(<form method="post" target="_top" action="#{esc(x.path)}"><div class="actions"><button class="btn">),
      esc(t(v, key)),
      ~s(</button><a class="btn ghost" href="#{esc(x.path)}/edit">),
      esc(t(v, "edit")),
      "</a></div></form>"
    ]
  end

  defp action("approved", v, _o, x), do: link(x.path, t(v, "refresh"), "ghost")

  defp action("signing", v, _o, %{sign: url}) when is_binary(url),
    do: link(url, t(v, "signing_button"))

  defp action("signed", v, _o, %{download: url}) when is_binary(url),
    do: link(url, t(v, "signed_button"))

  defp action(s, v, _o, %{again: url}) when s in ~w(expired declined rejected) and is_binary(url),
    do: link(url, t(v, "again"), "ghost")

  defp action(_state, _v, _o, _x), do: ""

  defp link(url, text, class \\ ""),
    do:
      ~s(<p class="mt"><a class="btn #{class}" target="_top" href="#{esc(url)}">#{esc(text)}</a></p>)

  defp facts(v, r, o, x) do
    c = r.body["company"] || %{}
    who = Enum.filter([r.body["name"], r.body["title"], r.body["email"]], & &1)

    [
      ~s(<dl class="facts">),
      for {key, value} <- [
            {"state_document", o && RequestForm.label(o, v.form, v.locale)},
            {"state_reference", x[:number]},
            {"state_company", c["legal_name"]},
            {"state_signatory", if(who != [], do: Enum.join(who, "\n"))}
          ],
          value not in [nil, ""] do
        ["<div><dt>", esc(t(v, key)), "</dt><dd>", esc(value), "</dd></div>"]
      end,
      "</dl>"
    ]
  end

  defp sheet(v, %{preview: %{} = p} = x) do
    [
      ~s(<div class="sheet" tabindex="0" role="region" aria-label="),
      esc(p.title),
      ~s("><article lang="),
      esc(p.locale),
      ~s(">),
      Page.article(p.markdown),
      ~s(</article></div><p class="mt"><a target="_blank" rel="noopener" href="#{esc(x.path)}/preview.pdf">),
      esc(t(v, "pdf")),
      "</a></p>"
    ]
  end

  defp sheet(v, _x), do: note(t(v, "no_preview"))

  @doc "A page that only says `key` and `<key>_text`."
  def message(v, key), do: shell(v, key, [h1(v, key), md(t(v, key <> "_text"))])

  # --- the preview of the builder ----------------------------------------------------------------------------------

  @doc "Page `kind` (`previews/0`) with sample values, for `RequestPages.preview/2`."
  def sample("pick", v, _p, offers, _o), do: pick(v, offers)

  def sample("sent", v, _p, _offers, _o),
    do: sent(put_in(v.form["verification"]["email"], "link"))

  def sample("code", v, _p, _offers, _o),
    do: sent(put_in(v.form["verification"]["email"], "code"))

  def sample("verify", v, _p, _offers, o), do: verify(v, o)
  def sample("closed", v, _p, _offers, _o), do: message(v, "closed")

  def sample("form", v, _p, offers, o) do
    captcha = if v.form["protection"]["captcha"]["mode"] == "always", do: %{script: ""}
    form(v, o, %{token: "", captcha: captcha, others: if(length(offers) > 1, do: "#")})
  end

  def sample(kind, v, p, _offers, o) do
    r = example(if(kind == "check", do: "verified", else: kind), v.locale)

    preview =
      with "check" <- kind,
           party = %Ket.Legal.Party{
             legal_name: "Example GmbH",
             address: "Beispielweg 1, 10115 Berlin",
             country: "DE",
             registration_number: "HRB 12345",
             website: "https://example.com",
             people: %{
               "signatory" => %{
                 "name" => r.body["name"],
                 "title" => "CEO",
                 "email" => r.body["email"]
               }
             }
           },
           {:ok, filled} <- RequestForm.filled(p, o, party, %{}, v.locale) do
        filled
      else
        _ -> nil
      end

    status(v, r, o, %{
      path: "#",
      preview: preview,
      sign: "#",
      download: "#",
      number: if(kind in ~w(signing signed), do: "DPA-2026-0001"),
      again: "#"
    })
  end

  defp example(status, locale),
    do: %{
      status: status,
      reason: if(status == "rejected", do: "member"),
      locale: locale,
      body: %{
        "company" => %{"legal_name" => "Example GmbH"},
        "name" => "Erika Muster",
        "title" => "CEO",
        "email" => "erika@example.com",
        "answer" => "…"
      }
    }

  # --- parts -------------------------------------------------------------------------------------------------------

  defp shell(v, key, body, head \\ "") do
    title = t(v, key)
    o = %{page: %{"theme" => v.form["theme"]}, locale: v.locale, nonce: v.nonce, base: v[:base]}
    Page.shell(title, [~s(<meta name="robots" content="noindex">), head], o, body)
  end

  defp h1(v, key, values \\ %{}), do: ["<h1>", esc(t(v, key, values)), "</h1>"]
  defp md(text), do: [~s(<div class="md"><p>), esc(text), "</p></div>"]
  defp note(text), do: [~s(<div class="note" role="status">), esc(text), "</div>"]

  defp button(text, class \\ ""),
    do: [~s(<div class="actions"><button class="btn #{class}">), esc(text), "</button></div>"]

  defp hidden(name, value),
    do: ~s(<input type="hidden" name="#{name}" value="#{esc(value || "")}">)

  # the choice of a language goes along
  defp lang(%{langs: [_, _ | _]} = v), do: hidden("lang", v.locale)
  defp lang(_v), do: ""

  defp languages(%{langs: [_, _ | _]} = v) do
    [
      ~s(<nav class="langs">),
      for {l, href} <- v.langs do
        current = if l == v.locale, do: ~s( aria-current="page")
        name = esc(DataRequests.Page.language(l))
        ~s(<a hreflang="#{esc(l)}" lang="#{esc(l)}" href="#{esc(href)}"#{current}>#{name}</a>)
      end,
      "</nav>"
    ]
  end

  defp languages(_v), do: ""

  defp esc(v), do: v |> to_string() |> Plug.HTML.html_escape()
end
